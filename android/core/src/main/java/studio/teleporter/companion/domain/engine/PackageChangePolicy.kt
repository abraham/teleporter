package studio.teleporter.companion.domain.engine

import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.gitreleases.VersionComparator

enum class PackageChangeAction {
    ADDED,
    REPLACED,
    REMOVED,
    IGNORED,
}

object PackageChangeDecision {
    const val ACTION_PACKAGE_ADDED = "android.intent.action.PACKAGE_ADDED"
    const val ACTION_PACKAGE_REPLACED = "android.intent.action.PACKAGE_REPLACED"
    const val ACTION_PACKAGE_REMOVED = "android.intent.action.PACKAGE_REMOVED"

    fun classify(action: String?, isReplacing: Boolean): PackageChangeAction = when (action) {
        ACTION_PACKAGE_REPLACED -> PackageChangeAction.REPLACED
        ACTION_PACKAGE_ADDED -> if (isReplacing) PackageChangeAction.REPLACED else PackageChangeAction.ADDED
        ACTION_PACKAGE_REMOVED -> if (isReplacing) PackageChangeAction.IGNORED else PackageChangeAction.REMOVED
        else -> PackageChangeAction.IGNORED
    }

    /**
     * Determines whether a pending update row for [pending] should be cleared after a package change.
     */
    fun shouldClearPendingUpdate(
        action: PackageChangeAction,
        pending: AvailableUpdate,
        newInstalledVersionCode: Long?,
    ): Boolean = when (action) {
        PackageChangeAction.IGNORED -> false
        PackageChangeAction.REMOVED -> true
        PackageChangeAction.ADDED, PackageChangeAction.REPLACED -> {
            val targetCode = pending.availableVersionCode
            when {
                newInstalledVersionCode == null -> false
                targetCode != null -> newInstalledVersionCode >= targetCode
                else -> newInstalledVersionCode > pending.installedVersionCode
            }
        }
    }
}

/**
 * Reconciles pending [AvailableUpdate] entries against currently installed packages and synced
 * Git release metadata.
 */
object PendingUpdateReconciler {
    fun packagesToClear(
        pendingUpdates: List<AvailableUpdate>,
        installedApps: List<InstalledApp>,
        gitApps: List<GitReleaseApp> = emptyList(),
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

            val syncedGit = gitBySourceId[pending.sourceId]
            val syncedTag = syncedGit
                ?.takeIf { installed != null && it.lastInstallAppliesTo(installed) }
                ?.lastInstalledTag
            if (syncedTag != null &&
                VersionComparator.normalizeTag(syncedTag) == VersionComparator.normalizeTag(pending.availableVersionLabel)
            ) {
                return@mapNotNull pending.packageName
            }

            null
        }
    }
}
