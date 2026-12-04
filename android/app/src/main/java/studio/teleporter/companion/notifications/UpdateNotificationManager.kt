package studio.teleporter.companion.notifications

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import studio.teleporter.companion.MainActivity
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionPreferences
import studio.teleporter.companion.data.db.NotificationHistory

data class NotificationContent(
    val title: String,
    val text: String,
    val inboxLines: List<String>,
    val summaryText: String?,
)

sealed class NotificationDecision {
    data object Cancel : NotificationDecision()
    data object SuppressDuplicate : NotificationDecision()
    data class Post(val digest: String, val content: NotificationContent) : NotificationDecision()
}

object NotificationDeduplicator {
    val WEEKLY_REMINDER_MILLIS: Long = TimeUnit.DAYS.toMillis(7)
    private const val MAX_INBOX_LINES = 5

    fun computeDigest(updates: List<AvailableUpdateEntity>): String {
        val canonical = updates
            .sortedBy { it.packageName }
            .joinToString("\n") { u ->
                "${u.packageName}|${u.availableVersionLabel}|${u.availableVersionCode ?: ""}"
            }
        val bytes = MessageDigest.getInstance("SHA-256").digest(canonical.toByteArray(StandardCharsets.UTF_8))
        return buildString(bytes.size * 2) {
            for (b in bytes) append(String.format("%02x", b))
        }
    }

    fun formatContent(updates: List<AvailableUpdateEntity>): NotificationContent {
        val sorted = updates.sortedBy { it.appName.lowercase() }
        if (sorted.size == 1) {
            val u = sorted.first()
            return NotificationContent(
                title = "Update available for ${u.appName}",
                text = "${u.installedVersionName} → ${u.availableVersionLabel} • Connect to Teleporter Studio on your Mac to update",
                inboxLines = listOf("${u.appName} ${u.installedVersionName} → ${u.availableVersionLabel}"),
                summaryText = null,
            )
        }
        val visible = sorted.take(MAX_INBOX_LINES)
            .map { "${it.appName} ${it.installedVersionName} → ${it.availableVersionLabel}" }
        val overflow = sorted.size - visible.size
        val summary = if (overflow > 0) "+ $overflow more" else null
        return NotificationContent(
            title = "${sorted.size} app updates available",
            text = "Connect to Teleporter Studio on your Mac to update",
            inboxLines = visible,
            summaryText = summary,
        )
    }

    fun decide(
        updates: List<AvailableUpdateEntity>,
        history: NotificationHistory,
        nowEpochMillis: Long,
        weeklyReminderEnabled: Boolean,
        reminderIntervalMillis: Long = WEEKLY_REMINDER_MILLIS,
    ): NotificationDecision {
        if (updates.isEmpty()) {
            return NotificationDecision.Cancel
        }

        val digest = computeDigest(updates)
        if (history.lastNotifiedDigest == digest) {
            val lastAt = history.lastNotifiedEpochMillis
            val reminderDue = weeklyReminderEnabled && lastAt != null && (nowEpochMillis - lastAt) >= reminderIntervalMillis
            if (!reminderDue) {
                return NotificationDecision.SuppressDuplicate
            }
        }

        return NotificationDecision.Post(
            digest = digest,
            content = formatContent(updates),
        )
    }
}

class UpdateNotificationManager(
    private val context: Context,
    private val preferences: CompanionPreferences,
) {
    private val appContext = context.applicationContext

    fun ensureChannel() {
        val manager = appContext.getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "App Updates",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Notifications when updates for sideloaded apps are ready to install via Teleporter Studio."
        }
        manager.createNotificationChannel(channel)
    }

    fun notifyIfNeeded(
        updates: List<AvailableUpdateEntity>,
        nowEpochMillis: Long = System.currentTimeMillis(),
    ) {
        ensureChannel()
        val settings = preferences.settings.value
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
     * Called by `PackageChangeReceiver` when apps are installed/updated/removed from the Mac:
     * cancels the notification immediately when 0 updates remain, or silently updates the count.
     */
    fun refreshAfterPackageChange(remainingUpdates: List<AvailableUpdateEntity>) {
        if (remainingUpdates.isEmpty()) {
            cancel()
            return
        }
        val history = preferences.readNotificationHistory()
        if (history.lastNotifiedDigest != null) {
            ensureChannel()
            val content = NotificationDeduplicator.formatContent(remainingUpdates)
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

        val style = NotificationCompat.InboxStyle()
        content.inboxLines.forEach { style.addLine(it) }
        content.summaryText?.let { style.setSummaryText(it) }

        val notification = NotificationCompat.Builder(appContext, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(content.title)
            .setContentText(content.text)
            .setStyle(style)
            .setContentIntent(tapPendingIntent)
            .addAction(0, "Check Again", checkAgainPendingIntent)
            .addAction(0, "Dismiss", dismissPendingIntent)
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
