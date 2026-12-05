package studio.teleporter.companion.ui

/**
 * Standard 4-state container for asynchronously loaded UI data.
 * Preserves [previousData] across refreshes and errors so already-loaded content remains visible.
 */
sealed interface AsyncState<out T> {
    data object Initial : AsyncState<Nothing>
    data class Loading<T>(val previousData: T? = null) : AsyncState<T>
    data class Success<T>(val data: T) : AsyncState<T>
    data class Error<T>(val message: String, val previousData: T? = null) : AsyncState<T>

    val dataOrNull: T?
        get() = when (this) {
            Initial -> null
            is Loading -> previousData
            is Success -> data
            is Error -> previousData
        }

    val isLoading: Boolean
        get() = this is Loading

    val errorOrNull: String?
        get() = (this as? Error)?.message
}

/**
 * Execution state for background update checks observed from WorkManager.
 */
sealed interface UpdateCheckStatus {
    data object Idle : UpdateCheckStatus
    data object Queued : UpdateCheckStatus
    data object Running : UpdateCheckStatus
    data class Failed(val message: String) : UpdateCheckStatus

    val isActive: Boolean
        get() = this is Queued || this is Running
}

/**
 * Submission lifecycle for dialogs backed by async persistence.
 */
sealed interface DialogSubmitState {
    data object Idle : DialogSubmitState
    data object Submitting : DialogSubmitState
    data object Succeeded : DialogSubmitState
    data class Failed(val message: String) : DialogSubmitState
}
