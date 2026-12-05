package studio.teleporter.companion.ui

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.DrawableRes
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.CenterAlignedTopAppBar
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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.net.URI
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import studio.teleporter.companion.AppContainer
import studio.teleporter.companion.BuildConfig
import studio.teleporter.companion.R
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.gitreleases.ApkAssetMatcher
import studio.teleporter.companion.data.gitreleases.GitRepoUrlParser
import studio.teleporter.companion.data.gitreleases.KeystoreTokenStore
import studio.teleporter.companion.data.scanner.SigningCertExtractor

private enum class CompanionTab(val label: String, @DrawableRes val iconRes: Int) {
    UPDATES("Updates", R.drawable.ic_system_update),
    MONITORED("Monitored", R.drawable.ic_apps),
    SOURCES("Sources", R.drawable.ic_source),
    SETTINGS("Settings", R.drawable.ic_settings),
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CompanionApp(container: AppContainer) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val snackbarHostState = remember { SnackbarHostState() }
    var selectedTab by rememberSaveable { mutableStateOf(CompanionTab.UPDATES) }

    var notificationsGranted by remember {
        mutableStateOf(
            Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        )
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

    var hasGitHubToken by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        hasGitHubToken = withContext(Dispatchers.IO) {
            !container.tokenStore.readToken(KeystoreTokenStore.ACCOUNT_GITHUB).isNullOrEmpty()
        }
    }

    val companionVersionLabel = remember(context) {
        runCatching {
            val info = context.packageManager.getPackageInfo(context.packageName, 0)
            "v${info.versionName ?: BuildConfig.VERSION_NAME} (${info.longVersionCode})"
        }.getOrDefault("v${BuildConfig.VERSION_NAME}")
    }

    val updates by container.repository.availableUpdates.collectAsStateWithLifecycle(initialValue = emptyList())
    val isCheckingNow by container.workScheduler.observeManualCheckRunning().collectAsStateWithLifecycle(initialValue = false)
    val installedApps by container.installedApps.collectAsStateWithLifecycle()
    val fdroidMatchedSources by container.fdroidMatchedSources.collectAsStateWithLifecycle()
    val fdroidRepos by container.repository.fdroidRepos.collectAsStateWithLifecycle(initialValue = emptyList())
    val gitApps by container.repository.gitReleaseApps.collectAsStateWithLifecycle(initialValue = emptyList())
    val ignoredList by container.repository.ignoredPackages.collectAsStateWithLifecycle(initialValue = emptyList())
    val settings by container.preferences.settings.collectAsStateWithLifecycle()
    val aapmStatus by container.advancedProtectionMonitor.status.collectAsStateWithLifecycle()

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
                        IconButton(
                            onClick = { container.workScheduler.enqueueImmediateCheck(wifiOnly = false) },
                            enabled = !isCheckingNow,
                        ) {
                            Icon(
                                Icons.Filled.Refresh,
                                contentDescription = if (isCheckingNow) {
                                    "Checking for updates"
                                } else {
                                    "Check for updates now"
                                },
                            )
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
                                val badgeDescription = if (updates.size == 1) {
                                    "1 update available"
                                } else {
                                    "${updates.size} updates available"
                                }
                                BadgedBox(
                                    badge = {
                                        Badge(
                                            modifier = Modifier.clearAndSetSemantics {
                                                contentDescription = badgeDescription
                                            },
                                        ) {
                                            Text("${updates.size}")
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
                    updates = updates,
                    lastCheckEpochMillis = settings.lastCheckEpochMillis,
                    lastCheckIssues = settings.lastCheckIssues,
                    isCheckingNow = isCheckingNow,
                    notificationsGranted = notificationsGranted,
                    onRequestNotifications = requestNotifications,
                    onCheckNow = { container.workScheduler.enqueueImmediateCheck(wifiOnly = false) },
                    onDismissIssues = { container.preferences.recordLastCheckIssues(emptyList()) },
                    onIgnorePackage = { pkg ->
                        scope.launch(Dispatchers.IO) {
                            container.repository.setIgnored(pkg, true)
                            container.notificationManager.refreshAfterPackageChange(
                                container.database.dao().getAvailableUpdates()
                            )
                        }
                    },
                )
                CompanionTab.MONITORED -> MonitoredAppsScreen(
                    installedApps = installedApps,
                    gitApps = gitApps,
                    ignoredPackages = ignoredList.toSet(),
                    fdroidMatchedSources = fdroidMatchedSources,
                    onRefresh = {
                        scope.launch(Dispatchers.IO) {
                            container.refreshInstalledApps()
                            container.refreshFDroidMatchedSources()
                        }
                    },
                    onToggleIgnored = { pkg, ignored ->
                        scope.launch(Dispatchers.IO) {
                            container.repository.setIgnored(pkg, ignored)
                        }
                    },
                    onLinkGitRepo = { installed, input ->
                        val parsed = GitRepoUrlParser.parse(input)
                            ?: return@MonitoredAppsScreen "Invalid GitHub repository URL."
                        if (!parsed.isSupportedInV1) {
                            return@MonitoredAppsScreen GitRepoUrlParser.UNSUPPORTED_NON_GITHUB_MESSAGE
                        }
                        val entity = GitReleaseAppEntity(
                            id = parsed.id,
                            provider = parsed.provider.name.lowercase(),
                            displayName = installed.appName,
                            repoUrl = parsed.canonicalUrl,
                            owner = parsed.owner,
                            repo = parsed.repo,
                            pinnedPackageName = installed.packageName,
                            pinnedSignerSha256 = installed.signerSha256s.firstOrNull(),
                            lastInstalledVersionCode = installed.versionCode.toInt(),
                            enabled = true,
                        )
                        scope.launch(Dispatchers.IO) {
                            container.repository.upsertGitReleaseApp(entity)
                        }
                        null
                    },
                )
                CompanionTab.SOURCES -> SourcesScreen(
                    fdroidRepos = fdroidRepos,
                    gitApps = gitApps,
                    onToggleFDroidRepo = { id, enabled ->
                        scope.launch(Dispatchers.IO) {
                            container.repository.setFDroidRepoEnabled(id, enabled)
                            container.refreshFDroidMatchedSources()
                        }
                    },
                    onAddFDroidRepo = { name, url, fingerprint ->
                        val uri = runCatching { URI(url.trim()) }.getOrNull()
                        if (uri == null || !uri.scheme.equals("https", ignoreCase = true) || uri.host.isNullOrBlank()) {
                            return@SourcesScreen "Enter a valid https:// F-Droid repository URL."
                        }
                        val normalizedFp = SigningCertExtractor.normalizeFingerprint(fingerprint)
                        if (normalizedFp.length != 64 || !normalizedFp.all { it in '0'..'9' || it in 'A'..'F' }) {
                            return@SourcesScreen "Enter a valid 64-character SHA-256 fingerprint."
                        }
                        val entity = FDroidRepoEntity(
                            id = "fdroid-${UUID.randomUUID().toString().take(8).lowercase()}",
                            name = name.trim().ifEmpty { uri.host ?: "Custom F-Droid Repo" },
                            url = url.trim(),
                            fingerprintSha256 = normalizedFp,
                            enabled = true,
                            priority = fdroidRepos.size,
                        )
                        scope.launch(Dispatchers.IO) {
                            container.repository.upsertFDroidRepo(entity)
                            container.refreshFDroidMatchedSources()
                        }
                        null
                    },
                    onDeleteFDroidRepo = { removed ->
                        scope.launch {
                            withContext(Dispatchers.IO) {
                                container.repository.deleteFDroidRepo(removed.id)
                                container.refreshFDroidMatchedSources()
                            }
                            val result = snackbarHostState.showSnackbar(
                                message = "Removed ${removed.name}",
                                actionLabel = "Undo",
                                duration = SnackbarDuration.Short,
                            )
                            if (result == SnackbarResult.ActionPerformed) {
                                withContext(Dispatchers.IO) {
                                    container.repository.upsertFDroidRepo(removed)
                                    container.refreshFDroidMatchedSources()
                                }
                            }
                        }
                    },
                    onToggleGitApp = { id, enabled ->
                        scope.launch(Dispatchers.IO) {
                            container.repository.setGitReleaseAppEnabled(id, enabled)
                        }
                    },
                    onDeleteGitApp = { removed ->
                        scope.launch {
                            withContext(Dispatchers.IO) {
                                container.repository.deleteGitReleaseApp(removed.id)
                            }
                            val result = snackbarHostState.showSnackbar(
                                message = "Removed ${removed.displayName}",
                                actionLabel = "Undo",
                                duration = SnackbarDuration.Short,
                            )
                            if (result == SnackbarResult.ActionPerformed) {
                                withContext(Dispatchers.IO) {
                                    container.repository.upsertGitReleaseApp(removed)
                                }
                            }
                        }
                    },
                    onAddGitRepo = { input, displayName, regex, includePre ->
                        val parsed = GitRepoUrlParser.parse(input)
                            ?: return@SourcesScreen "Invalid GitHub repository URL."
                        if (!parsed.isSupportedInV1) {
                            return@SourcesScreen GitRepoUrlParser.UNSUPPORTED_NON_GITHUB_MESSAGE
                        }
                        ApkAssetMatcher.validateFilterRegex(regex)?.let { return@SourcesScreen it }
                        val entity = GitReleaseAppEntity(
                            id = parsed.id,
                            provider = parsed.provider.name.lowercase(),
                            displayName = displayName.trim().ifEmpty { parsed.repo },
                            repoUrl = parsed.canonicalUrl,
                            owner = parsed.owner,
                            repo = parsed.repo,
                            assetFilterRegex = regex,
                            includePrereleases = includePre,
                            enabled = true,
                        )
                        scope.launch(Dispatchers.IO) {
                            container.repository.upsertGitReleaseApp(entity)
                        }
                        null
                    },
                )
                CompanionTab.SETTINGS -> SettingsScreen(
                    settings = settings,
                    advancedProtectionStatus = aapmStatus,
                    hasGitHubToken = hasGitHubToken,
                    notificationsGranted = notificationsGranted,
                    companionVersionLabel = companionVersionLabel,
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
                    onWeeklyReminderChange = { enabled ->
                        container.preferences.setWeeklyReminderEnabled(enabled)
                    },
                    onSaveGitHubToken = { token ->
                        scope.launch {
                            val saved = withContext(Dispatchers.IO) {
                                runCatching {
                                    container.tokenStore.saveToken(KeystoreTokenStore.ACCOUNT_GITHUB, token)
                                }
                            }
                            if (saved.isSuccess) {
                                hasGitHubToken = true
                                snackbarHostState.showSnackbar("GitHub token saved")
                            } else {
                                snackbarHostState.showSnackbar(
                                    "Failed to save token: ${saved.exceptionOrNull()?.message ?: "Keystore error"}"
                                )
                            }
                        }
                    },
                    onClearGitHubToken = {
                        scope.launch {
                            withContext(Dispatchers.IO) {
                                container.tokenStore.deleteToken(KeystoreTokenStore.ACCOUNT_GITHUB)
                            }
                            hasGitHubToken = false
                            snackbarHostState.showSnackbar("GitHub token removed")
                        }
                    },
                    onRequestNotifications = requestNotifications,
                )
            }
        }
    }
}
