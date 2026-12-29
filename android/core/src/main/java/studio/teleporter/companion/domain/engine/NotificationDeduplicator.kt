package studio.teleporter.companion.domain.engine

import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.NotificationHistory

/** The updates to notify about, sorted by app name. The app turns them into localized text. */
data class NotificationContent(val updates: List<AvailableUpdate>) {
    val listedUpdates: List<AvailableUpdate> get() = updates.take(MAX_LISTED_UPDATES)
    val unlistedCount: Int get() = updates.size - listedUpdates.size

    private companion object {
        const val MAX_LISTED_UPDATES = 5
    }
}

sealed class NotificationDecision {
    data object Cancel : NotificationDecision()
    data object SuppressDuplicate : NotificationDecision()
    data class Post(val digest: String, val content: NotificationContent) : NotificationDecision()
}

object NotificationDeduplicator {
    val WEEKLY_REMINDER_MILLIS: Long = TimeUnit.DAYS.toMillis(7)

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

    fun contentFor(updates: List<AvailableUpdate>): NotificationContent =
        NotificationContent(updates.sortedBy { it.appName.lowercase() })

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
            content = contentFor(updates),
        )
    }
}
