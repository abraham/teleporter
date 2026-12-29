package studio.teleporter.companion.ui

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SheetValue
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.dp
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import studio.teleporter.companion.R

private fun isNotificationPermissionGranted(context: Context): Boolean =
    Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
        ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
        PackageManager.PERMISSION_GRANTED

/** True once the user has declined the permission while Android would still ask again. */
private fun canExplainNotificationPermission(activity: Activity?): Boolean =
    activity != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
        ActivityCompat.shouldShowRequestPermissionRationale(activity, Manifest.permission.POST_NOTIFICATIONS)

private fun openAppNotificationSettings(context: Context) {
    val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
        putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    }
    runCatching { context.startActivity(intent) }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun CompanionApp(viewModel: CompanionViewModel) {
    val context = LocalContext.current
    val resources = LocalResources.current
    val activity = LocalActivity.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val snackbarHostState = remember { SnackbarHostState() }
    var showSettingsSheet by rememberSaveable { mutableStateOf(false) }
    var couldExplainBeforeRequest by rememberSaveable { mutableStateOf(false) }
    var showNotificationsBlockedDialog by rememberSaveable { mutableStateOf(false) }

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
        if (granted) {
            viewModel.setNotificationsEnabled(true)
        } else if (!couldExplainBeforeRequest && !canExplainNotificationPermission(activity)) {
            // Android has stopped asking, or the user closed the prompt without answering. It reports both the same way.
            showNotificationsBlockedDialog = true
        }
    }

    val enableNotifications: () -> Unit = {
        if (notificationsGranted) {
            viewModel.setNotificationsEnabled(true)
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            couldExplainBeforeRequest = canExplainNotificationPermission(activity)
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            viewModel.setNotificationsEnabled(true)
        }
    }

    LaunchedEffect(viewModel, snackbarHostState, resources) {
        viewModel.events.collect { event ->
            when (event) {
                is CompanionUiEvent.ShowError -> {
                    snackbarHostState.showSnackbar(
                        resources.getString(
                            R.string.error_with_detail,
                            resources.getString(event.messageRes),
                            event.detail ?: resources.getString(R.string.error_unexpected),
                        ),
                    )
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
            TopAppBar(
                title = { Text(stringResource(R.string.app_title)) },
                scrollBehavior = scrollBehavior,
                actions = {
                    val checkStatus = uiState.updateCheckStatus
                    val actionDescription = stringResource(
                        when (checkStatus) {
                            UpdateCheckStatus.Queued -> R.string.action_check_queued
                            UpdateCheckStatus.Running -> R.string.action_check_running
                            UpdateCheckStatus.Idle, is UpdateCheckStatus.Failed -> R.string.action_check_now
                        },
                    )
                    IconButton(
                        onClick = viewModel::checkForUpdatesNow,
                        enabled = !checkStatus.isActive,
                    ) {
                        if (checkStatus.isActive) {
                            LoadingIndicator(
                                modifier = Modifier
                                    .size(32.dp)
                                    .clearAndSetSemantics { contentDescription = actionDescription },
                            )
                        } else {
                            Icon(
                                painter = painterResource(R.drawable.ic_refresh),
                                contentDescription = actionDescription,
                            )
                        }
                    }

                    IconButton(onClick = { showSettingsSheet = true }) {
                        Icon(
                            painter = painterResource(R.drawable.ic_settings),
                            contentDescription = stringResource(R.string.settings),
                        )
                    }
                },
            )
        },
    ) { innerPadding ->
        val layoutDirection = LocalLayoutDirection.current
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(
                    start = innerPadding.calculateStartPadding(layoutDirection),
                    top = innerPadding.calculateTopPadding(),
                    end = innerPadding.calculateEndPadding(layoutDirection),
                ),
        ) {
            UpdatesScreen(
                updatesState = uiState.updatesState,
                settings = uiState.settings,
                updateCheckStatus = uiState.updateCheckStatus,
                notificationsGranted = notificationsGranted,
                onEnableNotifications = enableNotifications,
                onCheckNow = viewModel::checkForUpdatesNow,
                onDismissIssues = viewModel::dismissLastCheckIssues,
                onDismissCheckError = viewModel::dismissUpdateCheckError,
                bottomInset = innerPadding.calculateBottomPadding(),
            )
        }
    }

    if (showSettingsSheet) {
        ModalBottomSheet(
            onDismissRequest = { showSettingsSheet = false },
            sheetState = rememberBottomSheetState(
                initialValue = SheetValue.Hidden,
                enabledValues = setOf(SheetValue.Hidden, SheetValue.Expanded),
            ),
        ) {
            SettingsSheetContent(
                settings = uiState.settings,
                syncedSources = uiState.syncedSources,
                notificationsGranted = notificationsGranted,
                companionVersionLabel = uiState.companionVersionLabel,
                onNotificationsChange = { enabled ->
                    if (enabled) {
                        enableNotifications()
                    } else {
                        viewModel.setNotificationsEnabled(false)
                    }
                },
                onDailyChecksChange = viewModel::setDailyChecksEnabled,
                onWifiOnlyChange = viewModel::setWifiOnly,
            )
        }
    }

    if (showNotificationsBlockedDialog) {
        NotificationsBlockedDialog(
            onDismiss = { showNotificationsBlockedDialog = false },
            onOpenSettings = {
                showNotificationsBlockedDialog = false
                viewModel.setNotificationsEnabled(true)
                openAppNotificationSettings(context)
            },
        )
    }
}

@Composable
private fun NotificationsBlockedDialog(onDismiss: () -> Unit, onOpenSettings: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.notifications_blocked_title)) },
        text = { Text(stringResource(R.string.notifications_blocked_text)) },
        confirmButton = {
            TextButton(onClick = onOpenSettings) { Text(stringResource(R.string.open_settings)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.not_now)) }
        },
    )
}
