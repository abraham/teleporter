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
    lateinit var container: AppContainer
        private set

    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val packageChangeReceiver = PackageChangeReceiver()

    override fun onCreate() {
        super.onCreate()
        container = AppContainer(this)
        container.notificationManager.ensureChannel()
        registerPackageChangeReceiver()
        appScope.launch {
            container.repository.seedDefaultsIfEmpty()
            container.reconcilePendingUpdates()
            container.refreshFDroidMatchedSources()
        }
        container.workScheduler.schedulePeriodicCheck(
            settings = container.preferences.settings.value,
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
