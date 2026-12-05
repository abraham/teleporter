package studio.teleporter.companion

import android.app.Application
import android.content.Intent
import android.content.IntentFilter
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import studio.teleporter.companion.receiver.PackageChangeReceiver

class TeleporterApplication : Application() {
    // Thread-safe lazy initialization: ContentProvider Binder calls can run during cold process
    // startup before Application.onCreate() finishes on the main thread.
    val container: AppContainer by lazy { AppContainer(this) }

    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val packageChangeReceiver = PackageChangeReceiver()

    override fun onCreate() {
        super.onCreate()
        val appContainer = container
        appContainer.notificationManager.ensureChannel()
        registerPackageChangeReceiver()
        appScope.launch {
            appContainer.repository.seedDefaultsIfEmpty()
            appContainer.reconcilePendingUpdates()
            appContainer.refreshFDroidMatchedSources()
        }
        appContainer.workScheduler.schedulePeriodicCheck(
            settings = appContainer.preferences.settings.value,
            replaceExisting = false,
        )
    }

    private fun registerPackageChangeReceiver() {
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_PACKAGE_ADDED)
            addAction(Intent.ACTION_PACKAGE_REPLACED)
            addAction(Intent.ACTION_PACKAGE_REMOVED)
            addDataScheme("package")
        }
        ContextCompat.registerReceiver(
            this,
            packageChangeReceiver,
            filter,
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
    }
}
