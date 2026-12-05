package studio.teleporter.companion.domain

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.receiver.PackageChangeAction
import studio.teleporter.companion.receiver.PackageChangeDecision
import studio.teleporter.companion.receiver.PendingUpdateReconciler

/**
 * Owns the in-memory snapshot of installed packages and matched F-Droid sources, and serializes
 * pending-update reconciliation so cold-start (`Application.onCreate`) and foreground resume
 * (`MainActivity.onResume`) do not trigger duplicate `PackageManager` scans.
 */
class PackageReconciliationCoordinator(
    private val repository: CompanionRepository,
    private val scanInstalledApps: () -> List<InstalledAppInfo>,
    private val inspectPackage: (String) -> InstalledAppInfo?,
    private val resolveFDroidMatchedRepos: (
        List<FDroidRepoEntity>,
        List<InstalledAppInfo>,
        List<AvailableUpdateEntity>,
    ) -> Map<String, String>,
    private val hasActiveNotificationHistory: () -> Boolean,
    private val refreshNotifications: (List<AvailableUpdateEntity>) -> Unit,
    private val cancelNotification: () -> Unit,
    private val onPackageChanged: (String) -> Unit = {},
    private val clockMillis: () -> Long = System::currentTimeMillis,
    private val minRescanIntervalMillis: Long = DEFAULT_MIN_RESCAN_INTERVAL_MILLIS,
) {
    private val reconcileMutex = Mutex()
    private var lastReconciledAtMillis: Long? = null

    private val _installedApps = MutableStateFlow<List<InstalledAppInfo>>(emptyList())
    val installedApps: StateFlow<List<InstalledAppInfo>> = _installedApps.asStateFlow()

    private val _fdroidMatchedSources = MutableStateFlow<Map<String, String>>(emptyMap())
    val fdroidMatchedSources: StateFlow<Map<String, String>> = _fdroidMatchedSources.asStateFlow()

    fun refreshInstalledApps(): List<InstalledAppInfo> {
        val scanned = scanInstalledApps()
        _installedApps.value = scanned
        return scanned
    }

    suspend fun refreshFDroidMatchedSources(
        installedApps: List<InstalledAppInfo>? = null,
    ): Map<String, String> {
        val repos = repository.getFDroidRepos()
        val updates = repository.getAvailableUpdates()
        val installed = installedApps ?: _installedApps.value.ifEmpty { refreshInstalledApps() }
        val resolved = resolveFDroidMatchedRepos(repos, installed, updates)
        _fdroidMatchedSources.value = resolved
        return resolved
    }

    /**
     * Coalesced startup / foreground-resume reconciliation: serializes concurrent callers and skips
     * a redundant scan when a reconciliation completed within [minRescanIntervalMillis].
     */
    suspend fun reconcileAndRefreshIfStale(): List<InstalledAppInfo> = reconcileMutex.withLock {
        val now = clockMillis()
        val last = lastReconciledAtMillis
        val cached = _installedApps.value
        if (last != null && (now - last) < minRescanIntervalMillis && cached.isNotEmpty()) {
            return@withLock cached
        }
        val apps = refreshInstalledApps()
        reconcilePendingUpdatesInternal(apps)
        refreshFDroidMatchedSources(apps)
        lastReconciledAtMillis = clockMillis()
        apps
    }

    /**
     * Scans installed packages (or reuses [scannedApps]), clears any pending updates that were
     * installed or removed, and updates or cancels the active update notification.
     */
    suspend fun reconcilePendingUpdates(
        scannedApps: List<InstalledAppInfo>? = null,
    ): List<InstalledAppInfo> = reconcileMutex.withLock {
        val apps = scannedApps ?: refreshInstalledApps()
        reconcilePendingUpdatesInternal(apps)
        lastReconciledAtMillis = clockMillis()
        apps
    }

    suspend fun handlePackageChange(packageName: String, action: PackageChangeAction) =
        reconcileMutex.withLock {
            onPackageChanged(packageName)
            val pending = repository.getAvailableUpdates().firstOrNull { it.packageName == packageName }
            if (pending != null) {
                val inspected = if (action == PackageChangeAction.REMOVED) {
                    null
                } else {
                    inspectPackage(packageName)
                }
                if (PackageChangeDecision.shouldClearPendingUpdate(action, pending, inspected?.versionCode)) {
                    repository.onPackageUpdatedOrRemoved(packageName)
                    refreshNotifications(repository.getAvailableUpdates())
                }
            }
            val apps = refreshInstalledApps()
            refreshFDroidMatchedSources(apps)
            lastReconciledAtMillis = clockMillis()
        }

    private suspend fun reconcilePendingUpdatesInternal(apps: List<InstalledAppInfo>) {
        val pending = repository.getAvailableUpdates()
        val gitApps = repository.getGitReleaseApps()
        val toClear = PendingUpdateReconciler.packagesToClear(
            pendingUpdates = pending,
            installedApps = apps,
            gitApps = gitApps,
        )
        if (toClear.isNotEmpty()) {
            toClear.forEach { pkg -> repository.onPackageUpdatedOrRemoved(pkg) }
            refreshNotifications(repository.getAvailableUpdates())
        } else if (pending.isEmpty() && hasActiveNotificationHistory()) {
            cancelNotification()
        }
    }

    companion object {
        const val DEFAULT_MIN_RESCAN_INTERVAL_MILLIS = 2_000L
    }
}
