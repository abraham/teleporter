package studio.teleporter.companion.receiver

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import kotlinx.coroutines.launch
import studio.teleporter.companion.TeleporterApplication
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.gitreleases.VersionComparator
import studio.teleporter.companion.data.scanner.InstalledAppInfo

enum class PackageChangeAction {
    ADDED,
    REPLACED,
    REMOVED,
    IGNORED,
}

object PackageChangeDecision {
    fun classify(action: String?, isReplacing: Boolean): PackageChangeAction = when (action) {
        Intent.ACTION_PACKAGE_REPLACED -> PackageChangeAction.REPLACED
        Intent.ACTION_PACKAGE_ADDED -> if (isReplacing) PackageChangeAction.REPLACED else PackageChangeAction.ADDED
        Intent.ACTION_PACKAGE_REMOVED -> if (isReplacing) PackageChangeAction.IGNORED else PackageChangeAction.REMOVED
        else -> PackageChangeAction.IGNORED
    }

    /**
     * Determines whether a pending update row for [pending] should be cleared after a package change.
     */
    fun shouldClearPendingUpdate(
        action: PackageChangeAction,
        pending: AvailableUpdateEntity,
        newInstalledVersionCode: Long?,
    ): Boolean = when (action) {
        PackageChangeAction.IGNORED -> false
        PackageChangeAction.REMOVED -> true
        PackageChangeAction.ADDED, PackageChangeAction.REPLACED -> {
            val targetCode = pending.availableVersionCode
            when {
                newInstalledVersionCode == null -> false
                targetCode != null -> newInstalledVersionCode >= targetCode
                // GitHub/Git release updates don't know target versionCode ahead of install;
                // clear once the installed versionCode advances past what was installed when detected.
                else -> newInstalledVersionCode > pending.installedVersionCode
            }
        }
    }
}

/**
 * Reconciles pending [AvailableUpdateEntity] rows against the device's currently installed packages
 * and synced Git release metadata. Used on ADB sync (`getInstalledPackages` / `pushConfig`), app
 * startup, and activity resume because Android 8+ blocks manifest-declared `ACTION_PACKAGE_*`
 * implicit broadcasts.
 */
object PendingUpdateReconciler {
    fun packagesToClear(
        pendingUpdates: List<AvailableUpdateEntity>,
        installedApps: List<InstalledAppInfo>,
        gitApps: List<GitReleaseAppEntity> = emptyList(),
    ): List<String> {
        if (pendingUpdates.isEmpty()) return emptyList()
        val installedByPkg = installedApps.associateBy { it.packageName }
        val gitBySourceId = gitApps.associateBy { it.id }

        return pendingUpdates.mapNotNull { pending ->
            val installed = installedByPkg[pending.packageName]
            val clearedByPackageState = if (installed == null) {
                PackageChangeDecision.shouldClearPendingUpdate(PackageChangeAction.REMOVED, pending, null)
            } else {
                PackageChangeDecision.shouldClearPendingUpdate(
                    PackageChangeAction.REPLACED,
                    pending,
                    installed.versionCode,
                )
            }
            if (clearedByPackageState) {
                return@mapNotNull pending.packageName
            }

            // Also clear a Git release update if Mac synced a matching lastInstalledTag.
            val syncedGit = gitBySourceId[pending.sourceId]
            val syncedTag = syncedGit?.lastInstalledTag
            if (syncedTag != null &&
                VersionComparator.normalizeTag(syncedTag) == VersionComparator.normalizeTag(pending.availableVersionLabel)
            ) {
                return@mapNotNull pending.packageName
            }

            null
        }
    }
}

/**
 * Listens for `ACTION_PACKAGE_ADDED`, `ACTION_PACKAGE_REPLACED`, and `ACTION_PACKAGE_REMOVED`
 * so when the user installs or updates apps from Teleporter Studio on their Mac, local state
 * and notifications update immediately.
 */
class PackageChangeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val packageName = intent.data?.schemeSpecificPart?.takeIf { it.isNotBlank() } ?: return
        val isReplacing = intent.getBooleanExtra(Intent.EXTRA_REPLACING, false)
        val classified = PackageChangeDecision.classify(intent.action, isReplacing)
        if (classified == PackageChangeAction.IGNORED) return

        val app = context.applicationContext as? TeleporterApplication ?: return
        val pendingResult = goAsync()

        app.applicationScope.launch {
            try {
                app.container.packageReconciliationCoordinator.handlePackageChange(
                    packageName = packageName,
                    action = classified,
                )
            } finally {
                pendingResult.finish()
            }
        }
    }
}
