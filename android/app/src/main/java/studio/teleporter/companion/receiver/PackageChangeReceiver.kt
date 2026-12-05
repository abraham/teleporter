package studio.teleporter.companion.receiver

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import kotlinx.coroutines.launch
import studio.teleporter.companion.TeleporterApplication
import studio.teleporter.companion.domain.engine.PackageChangeAction
import studio.teleporter.companion.domain.engine.PackageChangeDecision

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
