package studio.teleporter.companion

import android.content.Context
import java.io.File
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.runBlocking
import studio.teleporter.companion.data.db.CompanionDatabase
import studio.teleporter.companion.data.db.CompanionPreferences
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.fdroid.FDroidRepoChecker
import studio.teleporter.companion.data.gitreleases.GitReleaseChecker
import studio.teleporter.companion.data.gitreleases.KeystoreTokenStore
import studio.teleporter.companion.data.scanner.AdvancedProtectionMonitor
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.data.scanner.PackageScanner
import studio.teleporter.companion.domain.SourceManagementCoordinator
import studio.teleporter.companion.notifications.UpdateNotificationManager
import studio.teleporter.companion.receiver.PackageChangeAction
import studio.teleporter.companion.receiver.PackageChangeDecision
import studio.teleporter.companion.receiver.PendingUpdateReconciler
import studio.teleporter.companion.sync.SyncProtocolCodec
import studio.teleporter.companion.sync.SyncSocketRequest
import studio.teleporter.companion.sync.SyncSocketResponse
import studio.teleporter.companion.sync.SyncSocketServer
import studio.teleporter.companion.worker.FDroidSnapshotCache
import studio.teleporter.companion.worker.UpdateCheckEngine
import studio.teleporter.companion.worker.UpdateWorkScheduler

class AppContainer(context: Context) {
    private val appContext = context.applicationContext
    val database: CompanionDatabase = CompanionDatabase.open(appContext)
    val preferences: CompanionPreferences = CompanionPreferences(appContext)
    val repository: CompanionRepository = CompanionRepository(
        dao = database.dao(),
        readConfigUpdatedAt = preferences::readConfigUpdatedAt,
        recordConfigUpdatedAt = preferences::recordConfigUpdatedAt,
    )
    val tokenStore: KeystoreTokenStore = KeystoreTokenStore(appContext)
    val workScheduler: UpdateWorkScheduler = UpdateWorkScheduler(appContext)
    val packageScanner: PackageScanner = PackageScanner(appContext)
    val advancedProtectionMonitor: AdvancedProtectionMonitor = AdvancedProtectionMonitor(appContext)
    val notificationManager: UpdateNotificationManager = UpdateNotificationManager(appContext, preferences)
    val snapshotCache: FDroidSnapshotCache = FDroidSnapshotCache(File(appContext.cacheDir, "fdroid"))
    val updateCheckEngine: UpdateCheckEngine = UpdateCheckEngine(
        fdroidChecker = FDroidRepoChecker(),
        gitChecker = GitReleaseChecker(tokenStore = tokenStore),
        snapshotCache = snapshotCache,
    )
    val syncSocketServer: SyncSocketServer = SyncSocketServer(
        handler = ::dispatchSyncRequest,
    )
    val sourceManagementCoordinator: SourceManagementCoordinator = SourceManagementCoordinator(
        repository = repository,
        refreshFDroidMatchedSources = { refreshFDroidMatchedSources() },
        refreshNotifications = notificationManager::refreshAfterPackageChange,
    )
    val companionVersionLabel: String by lazy {
        runCatching {
            val info = appContext.packageManager.getPackageInfo(appContext.packageName, 0)
            "v${info.versionName ?: BuildConfig.VERSION_NAME} (${info.longVersionCode})"
        }.getOrDefault("v${BuildConfig.VERSION_NAME}")
    }

    private val _fdroidMatchedSources = MutableStateFlow<Map<String, String>>(emptyMap())
    val fdroidMatchedSources: StateFlow<Map<String, String>> = _fdroidMatchedSources.asStateFlow()

    suspend fun refreshFDroidMatchedSources(): Map<String, String> {
        val dao = database.dao()
        val repos = dao.getFDroidRepos()
        val updates = dao.getAvailableUpdates()
        val installed = _installedApps.value.ifEmpty { refreshInstalledApps() }
        val resolved = snapshotCache.resolveMatchedRepos(
            fdroidRepos = repos,
            installedApps = installed,
            availableUpdates = updates,
        )
        _fdroidMatchedSources.value = resolved
        return resolved
    }

    /**
     * Unified sync method dispatcher shared by `SyncContentProvider` (Binder) and `SyncSocketServer`
     * (`adb forward` fallback for payloads exceeding 256 KB).
     */
    fun dispatchSyncRequest(request: SyncSocketRequest): SyncSocketResponse = when (request.method) {
        SyncProtocolCodec.METHOD_PING -> {
            val versionCode = runCatching {
                appContext.packageManager.getPackageInfo(appContext.packageName, 0).longVersionCode
            }.getOrDefault(1L)
            val aapmEnabled = advancedProtectionMonitor.refresh() == AdvancedProtectionStatus.ENABLED
            SyncSocketResponse(
                ok = true,
                protocolVersion = SyncProtocolCodec.PROTOCOL_VERSION,
                companionVersionCode = versionCode,
                advancedProtectionEnabled = aapmEnabled,
            )
        }

        SyncProtocolCodec.METHOD_PULL_CONFIG -> {
            runCatching {
                val config = runBlocking {
                    repository.seedDefaultsIfEmpty()
                    repository.exportSyncConfig()
                }
                preferences.recordLastMacSync()
                SyncSocketResponse(
                    ok = true,
                    configBase64 = SyncProtocolCodec.encodeConfig(config),
                )
            }.getOrElse { SyncSocketResponse(ok = false, error = it.message ?: "pullConfig failed") }
        }

        SyncProtocolCodec.METHOD_PUSH_CONFIG -> {
            val arg = request.arg
            if (arg.isNullOrBlank()) {
                SyncSocketResponse(ok = false, error = "Missing base64url config argument")
            } else {
                runCatching {
                    val config = SyncProtocolCodec.decodeConfig(arg)
                    runBlocking {
                        repository.importSyncConfig(config)
                        reconcilePendingUpdates()
                        notificationManager.refreshAfterPackageChange(
                            database.dao().getAvailableUpdates()
                        )
                    }
                    preferences.recordLastMacSync()
                    SyncSocketResponse(
                        ok = true,
                        appliedUpdatedAt = config.updatedAt,
                    )
                }.getOrElse { SyncSocketResponse(ok = false, error = it.message ?: "pushConfig failed") }
            }
        }

        SyncProtocolCodec.METHOD_GET_INSTALLED_PACKAGES -> {
            runCatching {
                val apps = runBlocking { reconcilePendingUpdates() }
                SyncSocketResponse(
                    ok = true,
                    packagesBase64 = SyncProtocolCodec.encodeInstalledPackages(apps),
                )
            }.getOrElse { SyncSocketResponse(ok = false, error = it.message ?: "getInstalledPackages failed") }
        }

        else -> SyncSocketResponse(ok = false, error = "Unknown sync method: ${request.method}")
    }

    private val _installedApps = MutableStateFlow<List<InstalledAppInfo>>(emptyList())
    val installedApps: StateFlow<List<InstalledAppInfo>> = _installedApps.asStateFlow()

    fun refreshInstalledApps(): List<InstalledAppInfo> {
        val scanned = packageScanner.scanInstalledApps()
        _installedApps.value = scanned
        return scanned
    }

    /**
     * Scans installed packages (or reuses [scannedApps]), clears any pending updates that were
     * installed or removed, and updates or cancels the active update notification.
     */
    suspend fun reconcilePendingUpdates(
        scannedApps: List<InstalledAppInfo>? = null,
    ): List<InstalledAppInfo> {
        val apps = scannedApps ?: refreshInstalledApps()
        val dao = database.dao()
        val pending = dao.getAvailableUpdates()
        val gitApps = dao.getGitReleaseApps()
        val toClear = PendingUpdateReconciler.packagesToClear(
            pendingUpdates = pending,
            installedApps = apps,
            gitApps = gitApps,
        )
        if (toClear.isNotEmpty()) {
            toClear.forEach { pkg -> repository.onPackageUpdatedOrRemoved(pkg) }
            notificationManager.refreshAfterPackageChange(dao.getAvailableUpdates())
        } else if (pending.isEmpty() && preferences.readNotificationHistory().lastNotifiedDigest != null) {
            notificationManager.cancel()
        }
        return apps
    }

    suspend fun handlePackageChange(packageName: String, action: PackageChangeAction) {
        val dao = database.dao()
        val pending = dao.getAvailableUpdates().firstOrNull { it.packageName == packageName }
        if (pending != null) {
            val inspected = if (action == PackageChangeAction.REMOVED) {
                null
            } else {
                packageScanner.inspectPackage(packageName)
            }
            if (PackageChangeDecision.shouldClearPendingUpdate(action, pending, inspected?.versionCode)) {
                repository.onPackageUpdatedOrRemoved(packageName)
                val remaining = dao.getAvailableUpdates()
                notificationManager.refreshAfterPackageChange(remaining)
            }
        }
        refreshInstalledApps()
    }
}
