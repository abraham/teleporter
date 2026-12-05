package studio.teleporter.companion.domain

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.domain.engine.PackageChangeAction
import studio.teleporter.companion.domain.engine.PackageChangeDecision
import studio.teleporter.companion.domain.engine.PendingUpdateReconciler
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.InstalledApp

sealed interface InstalledAppsScanState {
    data object Initial : InstalledAppsScanState
    data class Loading(val previousApps: List<InstalledApp>? = null) : InstalledAppsScanState
    data class Success(val apps: List<InstalledApp>) : InstalledAppsScanState
    data class Error(val message: String, val previousApps: List<InstalledApp>? = null) : InstalledAppsScanState
}

/**
 * Owns the in-memory snapshot of installed packages and matched F-Droid sources, and serializes
 * pending-update reconciliation so cold-start (`Application.onCreate`) and foreground resume
 * (`MainActivity.onResume`) do not trigger duplicate `PackageManager` scans.
 */
class PackageReconciliationCoordinator(
    private val repository: CompanionRepository,
    private val scanInstalledApps: () -> List<InstalledApp>,
    private val inspectPackage: (String) -> InstalledApp?,
    private val resolveFDroidMatchedRepos: (
        List<FDroidRepo>,
        List<InstalledApp>,
        List<AvailableUpdate>,
    ) -> Map<String, String>,
    private val hasActiveNotificationHistory: () -> Boolean,
    private val refreshNotifications: (List<AvailableUpdate>) -> Unit,
    private val cancelNotification: () -> Unit,
    private val onPackageChanged: (String) -> Unit = {},
    private val clockMillis: () -> Long = System::currentTimeMillis,
    private val minRescanIntervalMillis: Long = DEFAULT_MIN_RESCAN_INTERVAL_MILLIS,
) {
    private val reconcileMutex = Mutex()
    private var lastReconciledAtMillis: Long? = null

    private val _installedApps = MutableStateFlow<List<InstalledApp>>(emptyList())
    val installedApps: StateFlow<List<InstalledApp>> = _installedApps.asStateFlow()

    private val _scanState = MutableStateFlow<InstalledAppsScanState>(InstalledAppsScanState.Initial)
    val scanState: StateFlow<InstalledAppsScanState> = _scanState.asStateFlow()

    private val _fdroidMatchedSources = MutableStateFlow<Map<String, String>>(emptyMap())
    val fdroidMatchedSources: StateFlow<Map<String, String>> = _fdroidMatchedSources.asStateFlow()

    fun refreshInstalledApps(): List<InstalledApp> {
        val previous = currentLoadedApps()
        _scanState.value = InstalledAppsScanState.Loading(previousApps = previous)
        return try {
            val scanned = scanInstalledApps()
            _installedApps.value = scanned
            _scanState.value = InstalledAppsScanState.Success(scanned)
            scanned
        } catch (e: Exception) {
            _scanState.value = InstalledAppsScanState.Error(
                message = e.message?.takeIf { it.isNotBlank() } ?: "Failed to scan installed apps",
                previousApps = previous,
            )
            throw e
        }
    }

    suspend fun refreshInstalledAppsAndSources(): List<InstalledApp> = reconcileMutex.withLock {
        val previous = currentLoadedApps()
        _scanState.value = InstalledAppsScanState.Loading(previousApps = previous)
        try {
            val scanned = scanInstalledApps()
            _installedApps.value = scanned
            refreshFDroidMatchedSources(scanned)
            _scanState.value = InstalledAppsScanState.Success(scanned)
            lastReconciledAtMillis = clockMillis()
            scanned
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            _scanState.value = InstalledAppsScanState.Error(
                message = e.message?.takeIf { it.isNotBlank() } ?: "Failed to scan installed apps",
                previousApps = previous,
            )
            throw e
        }
    }

    suspend fun refreshFDroidMatchedSources(
        installedApps: List<InstalledApp>? = null,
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
    suspend fun reconcileAndRefreshIfStale(): List<InstalledApp> = reconcileMutex.withLock {
        val now = clockMillis()
        val last = lastReconciledAtMillis
        val cached = _installedApps.value
        if (last != null &&
            (now - last) < minRescanIntervalMillis &&
            _scanState.value is InstalledAppsScanState.Success
        ) {
            return@withLock cached
        }
        val previous = currentLoadedApps()
        _scanState.value = InstalledAppsScanState.Loading(previousApps = previous)
        try {
            val apps = scanInstalledApps()
            _installedApps.value = apps
            reconcilePendingUpdatesInternal(apps)
            refreshFDroidMatchedSources(apps)
            _scanState.value = InstalledAppsScanState.Success(apps)
            lastReconciledAtMillis = clockMillis()
            apps
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            _scanState.value = InstalledAppsScanState.Error(
                message = e.message?.takeIf { it.isNotBlank() } ?: "Failed to scan installed apps",
                previousApps = previous,
            )
            previous.orEmpty()
        }
    }

    /**
     * Scans installed packages (or reuses [scannedApps]), clears any pending updates that were
     * installed or removed, and updates or cancels the active update notification.
     */
    suspend fun reconcilePendingUpdates(
        scannedApps: List<InstalledApp>? = null,
    ): List<InstalledApp> = reconcileMutex.withLock {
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

    private fun currentLoadedApps(): List<InstalledApp>? = when (val state = _scanState.value) {
        InstalledAppsScanState.Initial -> null
        is InstalledAppsScanState.Loading -> state.previousApps
        is InstalledAppsScanState.Success -> state.apps
        is InstalledAppsScanState.Error -> state.previousApps
    }

    private suspend fun reconcilePendingUpdatesInternal(apps: List<InstalledApp>) {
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
