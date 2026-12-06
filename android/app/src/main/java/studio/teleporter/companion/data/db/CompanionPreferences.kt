package studio.teleporter.companion.data.db

import android.content.Context
import java.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import studio.teleporter.companion.domain.model.NotificationHistory

data class CompanionSettings(
    val dailyChecksEnabled: Boolean = true,
    val notificationsEnabled: Boolean = true,
    val checkIntervalHours: Long = DEFAULT_CHECK_INTERVAL_HOURS,
    val wifiOnly: Boolean = true,
    val weeklyReminderEnabled: Boolean = true,
    val lastCheckEpochMillis: Long? = null,
    val lastMacSyncEpochMillis: Long? = null,
    val githubRateLimitRemaining: Int? = null,
    val githubRateLimitTotal: Int? = null,
    val lastCheckIssues: List<String> = emptyList(),
) {
    companion object {
        const val DEFAULT_CHECK_INTERVAL_HOURS = 24L
        val SUPPORTED_INTERVALS_HOURS = listOf(12L, 24L, 48L)
    }
}

class CompanionPreferences(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private val _settings = MutableStateFlow(readCurrent())
    val settings: StateFlow<CompanionSettings> = _settings.asStateFlow()

    fun setDailyChecksEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_DAILY_CHECKS_ENABLED, enabled).apply()
        _settings.value = readCurrent()
    }

    fun setNotificationsEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_NOTIFICATIONS_ENABLED, enabled).apply()
        _settings.value = readCurrent()
    }

    fun setCheckIntervalHours(hours: Long) {
        val clamped = if (hours in CompanionSettings.SUPPORTED_INTERVALS_HOURS) {
            hours
        } else {
            CompanionSettings.DEFAULT_CHECK_INTERVAL_HOURS
        }
        prefs.edit().putLong(KEY_INTERVAL_HOURS, clamped).apply()
        _settings.value = readCurrent()
    }

    fun setWifiOnly(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_WIFI_ONLY, enabled).apply()
        _settings.value = readCurrent()
    }

    fun setWeeklyReminderEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_WEEKLY_REMINDER, enabled).apply()
        _settings.value = readCurrent()
    }

    fun recordLastCheck(
        epochMillis: Long = System.currentTimeMillis(),
        issues: List<String> = emptyList(),
    ) {
        val editor = prefs.edit().putLong(KEY_LAST_CHECK, epochMillis)
        if (issues.isEmpty()) {
            editor.remove(KEY_LAST_CHECK_ISSUES)
        } else {
            editor.putString(KEY_LAST_CHECK_ISSUES, issues.joinToString("\n"))
        }
        editor.apply()
        _settings.value = readCurrent()
    }

    fun recordLastCheckIssues(issues: List<String>) {
        val editor = prefs.edit()
        if (issues.isEmpty()) {
            editor.remove(KEY_LAST_CHECK_ISSUES)
        } else {
            editor.putString(KEY_LAST_CHECK_ISSUES, issues.joinToString("\n"))
        }
        editor.apply()
        _settings.value = readCurrent()
    }

    fun recordLastMacSync(epochMillis: Long = System.currentTimeMillis()) {
        prefs.edit().putLong(KEY_LAST_MAC_SYNC, epochMillis).apply()
        _settings.value = readCurrent()
    }

    fun readConfigUpdatedAt(): String? = prefs.getString(KEY_CONFIG_UPDATED_AT, null)

    fun recordConfigUpdatedAt(isoTimestamp: String = Instant.now().toString()) {
        prefs.edit().putString(KEY_CONFIG_UPDATED_AT, isoTimestamp).apply()
    }

    fun recordGitHubRateLimit(remaining: Int?, limit: Int?) {
        if (remaining == null && limit == null) return
        val editor = prefs.edit()
        if (remaining != null) editor.putInt(KEY_GH_RATE_REMAINING, remaining)
        if (limit != null) editor.putInt(KEY_GH_RATE_LIMIT, limit)
        editor.apply()
        _settings.value = readCurrent()
    }

    fun readNotificationHistory(): NotificationHistory {
        val digest = prefs.getString(KEY_NOTIFIED_DIGEST, null)
        val ts = prefs.getLong(KEY_NOTIFIED_AT, -1L).takeIf { it > 0L }
        return NotificationHistory(digest, ts)
    }

    fun recordNotified(digest: String, epochMillis: Long = System.currentTimeMillis()) {
        prefs.edit()
            .putString(KEY_NOTIFIED_DIGEST, digest)
            .putLong(KEY_NOTIFIED_AT, epochMillis)
            .apply()
    }

    fun clearNotificationHistory() {
        prefs.edit()
            .remove(KEY_NOTIFIED_DIGEST)
            .remove(KEY_NOTIFIED_AT)
            .apply()
    }

    private fun readCurrent(): CompanionSettings {
        val lastCheck = prefs.getLong(KEY_LAST_CHECK, -1L).takeIf { it > 0L }
        val lastMacSync = prefs.getLong(KEY_LAST_MAC_SYNC, -1L).takeIf { it > 0L }
        val ghRemaining = prefs.getInt(KEY_GH_RATE_REMAINING, -1).takeIf { it >= 0 }
        val ghLimit = prefs.getInt(KEY_GH_RATE_LIMIT, -1).takeIf { it > 0 }
        val lastCheckIssues = prefs.getString(KEY_LAST_CHECK_ISSUES, null)
            ?.split("\n")
            ?.filter { it.isNotBlank() }
            .orEmpty()
        return CompanionSettings(
            dailyChecksEnabled = prefs.getBoolean(KEY_DAILY_CHECKS_ENABLED, true),
            notificationsEnabled = prefs.getBoolean(KEY_NOTIFICATIONS_ENABLED, true),
            checkIntervalHours = prefs.getLong(
                KEY_INTERVAL_HOURS,
                CompanionSettings.DEFAULT_CHECK_INTERVAL_HOURS,
            ),
            wifiOnly = prefs.getBoolean(KEY_WIFI_ONLY, true),
            weeklyReminderEnabled = prefs.getBoolean(KEY_WEEKLY_REMINDER, true),
            lastCheckEpochMillis = lastCheck,
            lastMacSyncEpochMillis = lastMacSync,
            githubRateLimitRemaining = ghRemaining,
            githubRateLimitTotal = ghLimit,
            lastCheckIssues = lastCheckIssues,
        )
    }

    companion object {
        private const val PREFS_NAME = "teleporter_companion_prefs"
        private const val KEY_DAILY_CHECKS_ENABLED = "daily_checks_enabled"
        private const val KEY_NOTIFICATIONS_ENABLED = "notifications_enabled"
        private const val KEY_INTERVAL_HOURS = "check_interval_hours"
        private const val KEY_WIFI_ONLY = "wifi_only"
        private const val KEY_WEEKLY_REMINDER = "weekly_reminder_enabled"
        private const val KEY_LAST_CHECK = "last_check_epoch_millis"
        private const val KEY_LAST_MAC_SYNC = "last_mac_sync_epoch_millis"
        private const val KEY_CONFIG_UPDATED_AT = "config_updated_at"
        private const val KEY_NOTIFIED_DIGEST = "last_notified_digest"
        private const val KEY_NOTIFIED_AT = "last_notified_epoch_millis"
        private const val KEY_GH_RATE_REMAINING = "gh_rate_remaining"
        private const val KEY_GH_RATE_LIMIT = "gh_rate_limit"
        private const val KEY_LAST_CHECK_ISSUES = "last_check_issues"
    }
}
