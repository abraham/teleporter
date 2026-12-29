package studio.teleporter.companion.notifications

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Resources
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import studio.teleporter.companion.MainActivity
import studio.teleporter.companion.R
import studio.teleporter.companion.data.db.CompanionPreferences
import studio.teleporter.companion.domain.engine.NotificationContent
import studio.teleporter.companion.domain.engine.NotificationDecision
import studio.teleporter.companion.domain.engine.NotificationDeduplicator
import studio.teleporter.companion.domain.model.AvailableUpdate

class UpdateNotificationManager(
    private val context: Context,
    private val preferences: CompanionPreferences,
) {
    private val appContext = context.applicationContext

    fun ensureChannel() {
        val manager = appContext.getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            appContext.getString(R.string.notification_channel_name),
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = appContext.getString(R.string.notification_channel_description)
        }
        manager.createNotificationChannel(channel)
    }

    fun notifyIfNeeded(
        updates: List<AvailableUpdate>,
        nowEpochMillis: Long = System.currentTimeMillis(),
    ) {
        val settings = preferences.settings.value
        if (!settings.notificationsEnabled) {
            cancel()
            return
        }
        ensureChannel()
        val decision = NotificationDeduplicator.decide(
            updates = updates,
            history = preferences.readNotificationHistory(),
            nowEpochMillis = nowEpochMillis,
            weeklyReminderEnabled = settings.weeklyReminderEnabled,
        )

        when (decision) {
            NotificationDecision.Cancel -> cancel()
            NotificationDecision.SuppressDuplicate -> Unit
            is NotificationDecision.Post -> {
                if (post(decision.content, silentUpdate = false)) {
                    preferences.recordNotified(decision.digest, nowEpochMillis)
                }
            }
        }
    }

    /**
     * Called when apps are installed/updated/removed or ignored:
     * cancels the notification immediately when 0 updates remain, or silently updates the count.
     */
    fun refreshAfterPackageChange(remainingUpdates: List<AvailableUpdate>) {
        if (!preferences.settings.value.notificationsEnabled || remainingUpdates.isEmpty()) {
            cancel()
            return
        }
        val history = preferences.readNotificationHistory()
        if (history.lastNotifiedDigest != null) {
            ensureChannel()
            val content = NotificationDeduplicator.contentFor(remainingUpdates)
            if (post(content, silentUpdate = true)) {
                preferences.recordNotified(
                    NotificationDeduplicator.computeDigest(remainingUpdates),
                    history.lastNotifiedEpochMillis ?: System.currentTimeMillis(),
                )
            }
        }
    }

    fun cancel() {
        NotificationManagerCompat.from(appContext).cancel(NOTIFICATION_ID)
        preferences.clearNotificationHistory()
    }

    private fun post(content: NotificationContent, silentUpdate: Boolean): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                appContext,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) return false
        }

        val tapIntent = Intent(appContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val tapPendingIntent = PendingIntent.getActivity(
            appContext,
            0,
            tapIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val dismissIntent = Intent(appContext, NotificationActionReceiver::class.java).apply {
            action = NotificationActionReceiver.ACTION_DISMISS
        }
        val dismissPendingIntent = PendingIntent.getBroadcast(
            appContext,
            1,
            dismissIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val checkAgainIntent = Intent(appContext, NotificationActionReceiver::class.java).apply {
            action = NotificationActionReceiver.ACTION_CHECK_AGAIN
        }
        val checkAgainPendingIntent = PendingIntent.getBroadcast(
            appContext,
            2,
            checkAgainIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val resources = appContext.resources
        val style = NotificationCompat.InboxStyle()
        content.listedUpdates.forEach {
            style.addLine(resources.getString(R.string.notification_line, it.appName, it.versionChangeLabel))
        }
        if (content.unlistedCount > 0) {
            style.setSummaryText(
                resources.getQuantityString(R.plurals.notification_more, content.unlistedCount, content.unlistedCount),
            )
        }

        val notification = NotificationCompat.Builder(appContext, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_teleporter)
            .setContentTitle(content.title(resources))
            .setContentText(content.text(resources))
            .setStyle(style)
            .setContentIntent(tapPendingIntent)
            .addAction(0, resources.getString(R.string.notification_check_again), checkAgainPendingIntent)
            .addAction(0, resources.getString(R.string.dismiss), dismissPendingIntent)
            .setAutoCancel(true)
            .setOnlyAlertOnce(silentUpdate)
            .build()

        NotificationManagerCompat.from(appContext).notify(NOTIFICATION_ID, notification)
        return true
    }

    companion object {
        const val CHANNEL_ID = "updates_available"
        const val NOTIFICATION_ID = 1001
    }
}

internal fun NotificationContent.title(resources: Resources): String {
    val single = updates.singleOrNull()
    return if (single != null) {
        resources.getString(R.string.notification_title_single, single.appName)
    } else {
        resources.getQuantityString(R.plurals.notification_title_multiple, updates.size, updates.size)
    }
}

internal fun NotificationContent.text(resources: Resources): String {
    val single = updates.singleOrNull()
    return if (single != null) {
        resources.getString(R.string.notification_text_single, single.versionChangeLabel)
    } else {
        resources.getString(R.string.notification_text_multiple)
    }
}
