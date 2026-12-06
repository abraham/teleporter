package studio.teleporter.companion.ui

import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import studio.teleporter.companion.AppContainer
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitReleaseApp

data class SyncedSourcesSummary(
    val fdroidRepoCount: Int = 0,
    val gitAppCount: Int = 0,
)

data class CompanionUiState(
    val updatesState: AsyncState<List<AvailableUpdate>> = AsyncState.Initial,
    val updateCheckStatus: UpdateCheckStatus = UpdateCheckStatus.Idle,
    val syncedSources: SyncedSourcesSummary = SyncedSourcesSummary(),
    val settings: CompanionSettings = CompanionSettings(),
    val companionVersionLabel: String = "",
) {
    val updates: List<AvailableUpdate>
        get() = updatesState.dataOrNull.orEmpty()

    val isCheckingNow: Boolean
        get() = updateCheckStatus.isActive
}

sealed class CompanionUiEvent {
    data class ShowMessage(val message: String) : CompanionUiEvent()
}

class CompanionViewModel(
    availableUpdates: Flow<List<AvailableUpdate>>,
    updateCheckStatus: Flow<UpdateCheckStatus>,
    fdroidRepos: Flow<List<FDroidRepo>>,
    gitApps: Flow<List<GitReleaseApp>>,
    settings: Flow<CompanionSettings>,
    companionVersionLabel: String,
    private val onCheckNow: () -> Unit,
    private val onDismissIssues: () -> Unit,
    private val onUpdateDailyChecksEnabled: (Boolean) -> Unit,
    private val onUpdateNotificationsEnabled: (Boolean) -> Unit,
    private val onUpdateWifiOnly: (Boolean) -> Unit,
    coroutineScope: CoroutineScope? = null,
) : ViewModel() {

    private val scope: CoroutineScope = coroutineScope ?: viewModelScope
    private val dismissedFailedCheckMessage = MutableStateFlow<String?>(null)

    private val _events = Channel<CompanionUiEvent>(Channel.BUFFERED)
    val events: Flow<CompanionUiEvent> = _events.receiveAsFlow()

    private val updatesStateFlow: Flow<AsyncState<List<AvailableUpdate>>> = availableUpdates
        .map<List<AvailableUpdate>, AsyncState<List<AvailableUpdate>>> { AsyncState.Success(it) }
        .onStart { emit(AsyncState.Loading()) }
        .catch { e -> emit(AsyncState.Error(e.message ?: "Failed to load updates")) }

    private val syncedSourcesFlow: Flow<SyncedSourcesSummary> = combine(
        fdroidRepos.catch { emit(emptyList()) },
        gitApps.catch { emit(emptyList()) },
    ) { repos, apps ->
        SyncedSourcesSummary(
            fdroidRepoCount = repos.count { it.enabled },
            gitAppCount = apps.count { it.enabled },
        )
    }

    private val resolvedCheckStatusFlow: Flow<UpdateCheckStatus> = combine(
        updateCheckStatus.catch { e ->
            emit(UpdateCheckStatus.Failed(e.message ?: "Unable to observe update check status"))
        },
        dismissedFailedCheckMessage,
    ) { status, dismissedMsg ->
        when {
            status is UpdateCheckStatus.Failed && status.message == dismissedMsg -> UpdateCheckStatus.Idle
            else -> status
        }
    }

    val uiState: StateFlow<CompanionUiState> = combine(
        updatesStateFlow,
        resolvedCheckStatusFlow,
        syncedSourcesFlow,
        settings,
    ) { updatesState, checkStatus, syncedSources, currentSettings ->
        CompanionUiState(
            updatesState = updatesState,
            updateCheckStatus = checkStatus,
            syncedSources = syncedSources,
            settings = currentSettings,
            companionVersionLabel = companionVersionLabel,
        )
    }.stateIn(
        scope = scope,
        started = SharingStarted.WhileSubscribed(STOP_TIMEOUT_MILLIS),
        initialValue = CompanionUiState(companionVersionLabel = companionVersionLabel),
    )

    fun checkForUpdatesNow() {
        dismissedFailedCheckMessage.value = null
        try {
            onCheckNow()
        } catch (e: Exception) {
            emitError("Failed to start update check", e)
        }
    }

    fun dismissUpdateCheckError() {
        val current = uiState.value.updateCheckStatus
        if (current is UpdateCheckStatus.Failed) {
            dismissedFailedCheckMessage.value = current.message
        }
    }

    fun dismissLastCheckIssues() {
        try {
            onDismissIssues()
        } catch (e: Exception) {
            emitError("Failed to dismiss issues", e)
        }
    }

    fun setDailyChecksEnabled(enabled: Boolean) {
        try {
            onUpdateDailyChecksEnabled(enabled)
        } catch (e: Exception) {
            emitError("Failed to update daily checks setting", e)
        }
    }

    fun setNotificationsEnabled(enabled: Boolean) {
        try {
            onUpdateNotificationsEnabled(enabled)
        } catch (e: Exception) {
            emitError("Failed to update notification setting", e)
        }
    }

    fun setWifiOnly(wifiOnly: Boolean) {
        try {
            onUpdateWifiOnly(wifiOnly)
        } catch (e: Exception) {
            emitError("Failed to update network preference", e)
        }
    }

    private fun emitError(prefix: String, e: Exception) {
        val detail = e.message?.takeIf { it.isNotBlank() } ?: "Unexpected error"
        scope.launch {
            _events.send(CompanionUiEvent.ShowMessage("$prefix: $detail"))
        }
    }

    companion object {
        private const val STOP_TIMEOUT_MILLIS = 5_000L

        fun factory(container: AppContainer): ViewModelProvider.Factory = viewModelFactory {
            initializer {
                CompanionViewModel(
                    availableUpdates = container.repository.availableUpdates,
                    updateCheckStatus = container.workScheduler.observeUpdateCheckStatus(),
                    fdroidRepos = container.repository.fdroidRepos,
                    gitApps = container.repository.gitReleaseApps,
                    settings = container.preferences.settings,
                    companionVersionLabel = container.companionVersionLabel,
                    onCheckNow = { container.workScheduler.enqueueImmediateCheck(wifiOnly = false) },
                    onDismissIssues = { container.preferences.recordLastCheckIssues(emptyList()) },
                    onUpdateDailyChecksEnabled = { enabled ->
                        container.preferences.setDailyChecksEnabled(enabled)
                        container.workScheduler.syncPeriodicCheck(
                            settings = container.preferences.settings.value,
                            replaceExisting = true,
                        )
                    },
                    onUpdateNotificationsEnabled = { enabled ->
                        container.preferences.setNotificationsEnabled(enabled)
                        if (!enabled) {
                            container.notificationManager.cancel()
                        }
                    },
                    onUpdateWifiOnly = { wifiOnly ->
                        container.preferences.setWifiOnly(wifiOnly)
                        container.workScheduler.syncPeriodicCheck(
                            settings = container.preferences.settings.value,
                            replaceExisting = true,
                        )
                    },
                )
            }
        }
    }
}
