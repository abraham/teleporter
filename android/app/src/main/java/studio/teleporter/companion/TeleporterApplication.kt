package studio.teleporter.companion

import android.app.Application
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

class TeleporterApplication : Application() {
    lateinit var container: AppContainer
        private set

    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onCreate() {
        super.onCreate()
        container = AppContainer(this)
        container.notificationManager.ensureChannel()
        appScope.launch {
            container.repository.seedDefaultsIfEmpty()
            container.refreshInstalledApps()
        }
        container.workScheduler.schedulePeriodicCheck(
            settings = container.preferences.settings.value,
            replaceExisting = false,
        )
    }
}
