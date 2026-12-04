package studio.teleporter.companion.receiver

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import studio.teleporter.companion.TeleporterApplication
import studio.teleporter.companion.data.db.AvailableUpdateEntity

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

        CoroutineScope(Dispatchers.IO).launch {
            try {
                app.container.handlePackageChange(packageName = packageName, action = classified)
            } finally {
                pendingResult.finish()
            }
        }
    }
}
