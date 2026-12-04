package studio.teleporter.companion

import android.content.Context
import java.io.File
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import studio.teleporter.companion.data.db.CompanionDatabase
import studio.teleporter.companion.data.db.CompanionPreferences
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.fdroid.FDroidRepoChecker
import studio.teleporter.companion.data.gitreleases.GitReleaseChecker
import studio.teleporter.companion.data.gitreleases.KeystoreTokenStore
import studio.teleporter.companion.data.scanner.AdvancedProtectionMonitor
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.data.scanner.PackageScanner
import studio.teleporter.companion.notifications.UpdateNotificationManager
import studio.teleporter.companion.receiver.PackageChangeAction
import studio.teleporter.companion.receiver.PackageChangeDecision
import studio.teleporter.companion.receiver.PendingUpdateReconciler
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
    val updateCheckEngine: UpdateCheckEngine = UpdateCheckEngine(
        fdroidChecker = FDroidRepoChecker(),
        gitChecker = GitReleaseChecker(tokenStore = tokenStore),
        snapshotCache = FDroidSnapshotCache(File(appContext.cacheDir, "fdroid")),
    )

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
