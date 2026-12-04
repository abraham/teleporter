package studio.teleporter.companion.data.scanner

import android.content.Context
import android.os.Build
import android.security.advancedprotection.AdvancedProtectionManager
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

enum class AdvancedProtectionStatus {
    ENABLED,
    DISABLED,
    UNAVAILABLE,
}

/**
 * Monitors Android 16+ (API 36+) device-level Advanced Protection Mode via `AdvancedProtectionManager`.
 */
class AdvancedProtectionMonitor(context: Context) {
    private val appContext = context.applicationContext
    private val _status = MutableStateFlow(queryCurrentStatus())
    val status: StateFlow<AdvancedProtectionStatus> = _status.asStateFlow()

    init {
        registerCallbackIfSupported()
    }

    fun refresh(): AdvancedProtectionStatus {
        val current = queryCurrentStatus()
        _status.value = current
        return current
    }

    private fun queryCurrentStatus(): AdvancedProtectionStatus {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.BAKLAVA) {
            return AdvancedProtectionStatus.UNAVAILABLE
        }
        return runCatching {
            val manager = appContext.getSystemService(AdvancedProtectionManager::class.java)
                ?: return AdvancedProtectionStatus.UNAVAILABLE
            if (manager.isAdvancedProtectionEnabled) {
                AdvancedProtectionStatus.ENABLED
            } else {
                AdvancedProtectionStatus.DISABLED
            }
        }.getOrDefault(AdvancedProtectionStatus.UNAVAILABLE)
    }

    private fun registerCallbackIfSupported() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.BAKLAVA) return
        runCatching {
            val manager = appContext.getSystemService(AdvancedProtectionManager::class.java) ?: return
            val callback = AdvancedProtectionManager.Callback { isEnabled ->
                _status.value = if (isEnabled) {
                    AdvancedProtectionStatus.ENABLED
                } else {
                    AdvancedProtectionStatus.DISABLED
                }
            }
            manager.registerAdvancedProtectionCallback(appContext.mainExecutor, callback)
        }
    }
}
