package studio.teleporter.companion

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import studio.teleporter.companion.data.db.CompanionDatabase
import studio.teleporter.companion.data.db.CompanionPreferences
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.data.scanner.PackageScanner
import studio.teleporter.companion.receiver.PackageChangeAction
import studio.teleporter.companion.receiver.PackageChangeDecision
import studio.teleporter.companion.worker.UpdateWorkScheduler

class AppContainer(context: Context) {
    val database: CompanionDatabase = CompanionDatabase.open(context)
    val repository: CompanionRepository = CompanionRepository(database.dao())
    val preferences: CompanionPreferences = CompanionPreferences(context)
    val workScheduler: UpdateWorkScheduler = UpdateWorkScheduler(context)
    val packageScanner: PackageScanner = PackageScanner(context)

    private val _installedApps = MutableStateFlow<List<InstalledAppInfo>>(emptyList())
    val installedApps: StateFlow<List<InstalledAppInfo>> = _installedApps.asStateFlow()

    fun refreshInstalledApps(): List<InstalledAppInfo> {
        val scanned = packageScanner.scanInstalledApps()
        _installedApps.value = scanned
        return scanned
    }

    suspend fun handlePackageChange(packageName: String, action: PackageChangeAction) {
        val pending = database.dao().getAvailableUpdates().firstOrNull { it.packageName == packageName }
        if (pending != null) {
            val inspected = if (action == PackageChangeAction.REMOVED) {
                null
            } else {
                packageScanner.inspectPackage(packageName)
            }
            if (PackageChangeDecision.shouldClearPendingUpdate(action, pending, inspected?.versionCode)) {
                repository.onPackageUpdatedOrRemoved(packageName)
            }
        }
        refreshInstalledApps()
    }
}
