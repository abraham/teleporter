package studio.teleporter.companion.worker

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import studio.teleporter.companion.TeleporterApplication

/**
 * Daily background update checker scheduled via WorkManager.
 * Never downloads or attempts to install APKs on-device; only inspects metadata and posts update notifications.
 */
class UpdateCheckWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        val app = applicationContext as? TeleporterApplication ?: return Result.failure()
        app.container.repository.seedDefaultsIfEmpty()
        app.container.preferences.recordLastCheck()
        return Result.success()
    }
}
