package studio.teleporter.companion.data.db

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

data class CompanionSettings(
    val checkIntervalHours: Long = DEFAULT_CHECK_INTERVAL_HOURS,
    val wifiOnly: Boolean = true,
    val lastCheckEpochMillis: Long? = null,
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

    fun recordLastCheck(epochMillis: Long = System.currentTimeMillis()) {
        prefs.edit().putLong(KEY_LAST_CHECK, epochMillis).apply()
        _settings.value = readCurrent()
    }

    private fun readCurrent(): CompanionSettings {
        val lastCheck = prefs.getLong(KEY_LAST_CHECK, -1L).takeIf { it > 0L }
        return CompanionSettings(
            checkIntervalHours = prefs.getLong(
                KEY_INTERVAL_HOURS,
                CompanionSettings.DEFAULT_CHECK_INTERVAL_HOURS,
            ),
            wifiOnly = prefs.getBoolean(KEY_WIFI_ONLY, true),
            lastCheckEpochMillis = lastCheck,
        )
    }

    companion object {
        private const val PREFS_NAME = "teleporter_companion_prefs"
        private const val KEY_INTERVAL_HOURS = "check_interval_hours"
        private const val KEY_WIFI_ONLY = "wifi_only"
        private const val KEY_LAST_CHECK = "last_check_epoch_millis"
    }
}
