package studio.teleporter.companion.worker

import android.content.Context
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map
import studio.teleporter.companion.data.db.CompanionSettings

class UpdateWorkScheduler(context: Context) {
    private val workManager = WorkManager.getInstance(context.applicationContext)

    fun observeManualCheckRunning(): Flow<Boolean> =
        workManager.getWorkInfosForUniqueWorkFlow(IMMEDIATE_WORK_NAME)
            .map { infos ->
                infos.any { it.state == WorkInfo.State.RUNNING || it.state == WorkInfo.State.ENQUEUED }
            }

    fun schedulePeriodicCheck(
        settings: CompanionSettings,
        replaceExisting: Boolean = false,
    ) {
        val constraints = buildConstraints(wifiOnly = settings.wifiOnly, requireBatteryNotLow = true)
        val request = PeriodicWorkRequestBuilder<UpdateCheckWorker>(
            settings.checkIntervalHours,
            TimeUnit.HOURS,
        )
            .setConstraints(constraints)
            .build()

        workManager.enqueueUniquePeriodicWork(
            PERIODIC_WORK_NAME,
            if (replaceExisting) ExistingPeriodicWorkPolicy.UPDATE else ExistingPeriodicWorkPolicy.KEEP,
            request,
        )
    }

    fun enqueueImmediateCheck(wifiOnly: Boolean = false) {
        val constraints = buildConstraints(wifiOnly = wifiOnly, requireBatteryNotLow = false)
        val request = OneTimeWorkRequestBuilder<UpdateCheckWorker>()
            .setConstraints(constraints)
            .build()

        workManager.enqueueUniqueWork(
            IMMEDIATE_WORK_NAME,
            ExistingWorkPolicy.REPLACE,
            request,
        )
    }

    companion object {
        const val PERIODIC_WORK_NAME = "daily_update_check"
        const val IMMEDIATE_WORK_NAME = "manual_update_check"

        fun buildConstraints(wifiOnly: Boolean, requireBatteryNotLow: Boolean): Constraints =
            Constraints.Builder()
                .setRequiredNetworkType(if (wifiOnly) NetworkType.UNMETERED else NetworkType.CONNECTED)
                .setRequiresBatteryNotLow(requireBatteryNotLow)
                .build()
    }
}
