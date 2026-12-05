package studio.teleporter.companion.domain.engine

import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.NotificationHistory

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

    fun computeDigest(updates: List<AvailableUpdate>): String {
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

    fun formatContent(updates: List<AvailableUpdate>): NotificationContent {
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
        updates: List<AvailableUpdate>,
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
