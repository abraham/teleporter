package studio.teleporter.companion

import android.content.Context
import androidx.room.withTransaction
import java.io.File
import studio.teleporter.companion.data.db.CompanionDatabase
import studio.teleporter.companion.data.db.CompanionPreferences
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.fdroid.FDroidRepoChecker
import studio.teleporter.companion.data.gitreleases.GitReleaseChecker
import studio.teleporter.companion.data.gitreleases.KeystoreTokenStore
import studio.teleporter.companion.data.scanner.AdvancedProtectionMonitor
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.data.scanner.PackageScanner
import studio.teleporter.companion.domain.PackageReconciliationCoordinator
import studio.teleporter.companion.domain.SourceManagementCoordinator
import studio.teleporter.companion.notifications.UpdateNotificationManager
import studio.teleporter.companion.sync.SyncRequestHandler
import studio.teleporter.companion.sync.SyncSocketServer
import studio.teleporter.companion.worker.FDroidSnapshotCache
import studio.teleporter.companion.worker.UpdateCheckEngine
import studio.teleporter.companion.worker.UpdateWorkScheduler

class AppContainer(context: Context) {
    private val appContext = context.applicationContext
    private val database: CompanionDatabase = CompanionDatabase.open(appContext)

    val preferences: CompanionPreferences = CompanionPreferences(appContext)
    val repository: CompanionRepository = CompanionRepository(
        dao = database.dao(),
        readConfigUpdatedAt = preferences::readConfigUpdatedAt,
        recordConfigUpdatedAt = preferences::recordConfigUpdatedAt,
        inTransaction = { block -> database.withTransaction { block() } },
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
    val packageReconciliationCoordinator: PackageReconciliationCoordinator = PackageReconciliationCoordinator(
        repository = repository,
        scanInstalledApps = packageScanner::scanInstalledApps,
        inspectPackage = packageScanner::inspectPackage,
        resolveFDroidMatchedRepos = snapshotCache::resolveMatchedRepos,
        hasActiveNotificationHistory = { preferences.readNotificationHistory().lastNotifiedDigest != null },
        refreshNotifications = notificationManager::refreshAfterPackageChange,
        cancelNotification = notificationManager::cancel,
    )
    val sourceManagementCoordinator: SourceManagementCoordinator = SourceManagementCoordinator(
        repository = repository,
        refreshFDroidMatchedSources = { packageReconciliationCoordinator.refreshFDroidMatchedSources() },
        refreshNotifications = notificationManager::refreshAfterPackageChange,
    )
    val syncRequestHandler: SyncRequestHandler = SyncRequestHandler(
        repository = repository,
        readCompanionVersionCode = {
            runCatching {
                appContext.packageManager.getPackageInfo(appContext.packageName, 0).longVersionCode
            }.getOrDefault(1L)
        },
        isAdvancedProtectionEnabled = {
            advancedProtectionMonitor.refresh() == AdvancedProtectionStatus.ENABLED
        },
        reconcileAndRefreshInstalledApps = { packageReconciliationCoordinator.reconcilePendingUpdates() },
        refreshFDroidMatchedSources = { packageReconciliationCoordinator.refreshFDroidMatchedSources() },
        refreshNotifications = notificationManager::refreshAfterPackageChange,
        recordLastMacSync = preferences::recordLastMacSync,
    )
    val syncSocketServer: SyncSocketServer = SyncSocketServer(
        handler = syncRequestHandler::handle,
    )
    val companionVersionLabel: String by lazy {
        runCatching {
            val info = appContext.packageManager.getPackageInfo(appContext.packageName, 0)
            "v${info.versionName ?: BuildConfig.VERSION_NAME} (${info.longVersionCode})"
        }.getOrDefault("v${BuildConfig.VERSION_NAME}")
    }
}
