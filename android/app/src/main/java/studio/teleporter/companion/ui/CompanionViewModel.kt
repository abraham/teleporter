package studio.teleporter.companion.ui

import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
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
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import studio.teleporter.companion.AppContainer
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.domain.InstalledAppsScanState
import studio.teleporter.companion.domain.SourceManagementCoordinator
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.domain.model.TokenStore
import studio.teleporter.companion.domain.validation.FDroidRepoValidationResult
import studio.teleporter.companion.domain.validation.GitRepoValidationResult
import studio.teleporter.companion.domain.validation.SourceInputValidator

object CompanionActionKeys {
    const val REFRESH_INSTALLED_APPS = "refresh_installed_apps"
    fun ignorePackage(packageName: String) = "ignore:$packageName"
    fun toggleFDroidRepo(id: String) = "toggle_fdroid:$id"
    fun deleteFDroidRepo(id: String) = "delete_fdroid:$id"
    fun toggleGitApp(id: String) = "toggle_git:$id"
    fun deleteGitApp(id: String) = "delete_git:$id"
}

data class SourcesData(
    val fdroidRepos: List<FDroidRepo> = emptyList(),
    val gitApps: List<GitReleaseApp> = emptyList(),
)

data class CompanionUiState(
    val updatesState: AsyncState<List<AvailableUpdate>> = AsyncState.Initial,
    val updateCheckStatus: UpdateCheckStatus = UpdateCheckStatus.Idle,
    val installedAppsState: AsyncState<List<InstalledApp>> = AsyncState.Initial,
    val fdroidMatchedSources: Map<String, String> = emptyMap(),
    val sourcesState: AsyncState<SourcesData> = AsyncState.Initial,
    val ignoredPackages: Set<String> = emptySet(),
    val settings: CompanionSettings = CompanionSettings(),
    val advancedProtectionStatus: AdvancedProtectionStatus = AdvancedProtectionStatus.UNAVAILABLE,
    val githubTokenState: AsyncState<Boolean> = AsyncState.Initial,
    val isTokenActionInFlight: Boolean = false,
    val inFlightActions: Set<String> = emptySet(),
    val dialogSubmitState: DialogSubmitState = DialogSubmitState.Idle,
    val companionVersionLabel: String = "",
) {
    val updates: List<AvailableUpdate>
        get() = updatesState.dataOrNull.orEmpty()

    val isCheckingNow: Boolean
        get() = updateCheckStatus.isActive

    val installedApps: List<InstalledApp>
        get() = installedAppsState.dataOrNull.orEmpty()

    val fdroidRepos: List<FDroidRepo>
        get() = sourcesState.dataOrNull?.fdroidRepos.orEmpty()

    val gitApps: List<GitReleaseApp>
        get() = sourcesState.dataOrNull?.gitApps.orEmpty()

    val hasGitHubToken: Boolean
        get() = githubTokenState.dataOrNull ?: false
}

sealed class CompanionUiEvent {
    data class ShowMessage(val message: String) : CompanionUiEvent()
    data object TokenSaved : CompanionUiEvent()
    data class ShowUndoDeleteFDroidRepo(
        val repo: FDroidRepo,
        val removedUpdates: List<AvailableUpdate>,
    ) : CompanionUiEvent()
    data class ShowUndoDeleteGitApp(
        val app: GitReleaseApp,
        val removedUpdates: List<AvailableUpdate>,
    ) : CompanionUiEvent()
}

private data class SourcesSnapshot(
    val installedAppsState: AsyncState<List<InstalledApp>>,
    val fdroidMatchedSources: Map<String, String>,
    val sourcesState: AsyncState<SourcesData>,
    val ignoredPackages: Set<String>,
)

private data class StatusSnapshot(
    val updatesState: AsyncState<List<AvailableUpdate>>,
    val updateCheckStatus: UpdateCheckStatus,
    val settings: CompanionSettings,
    val advancedProtectionStatus: AdvancedProtectionStatus,
)

private data class ActionSnapshot(
    val githubTokenState: AsyncState<Boolean>,
    val isTokenActionInFlight: Boolean,
    val inFlightActions: Set<String>,
    val dialogSubmitState: DialogSubmitState,
)

class CompanionViewModel(
    availableUpdates: Flow<List<AvailableUpdate>>,
    updateCheckStatus: Flow<UpdateCheckStatus>,
    installedAppsScanState: Flow<InstalledAppsScanState>,
    fdroidMatchedSources: Flow<Map<String, String>>,
    fdroidRepos: Flow<List<FDroidRepo>>,
    gitApps: Flow<List<GitReleaseApp>>,
    ignoredPackages: Flow<List<String>>,
    settings: Flow<CompanionSettings>,
    advancedProtectionStatus: Flow<AdvancedProtectionStatus>,
    private val sourceCoordinator: SourceManagementCoordinator,
    private val tokenStore: TokenStore,
    companionVersionLabel: String,
    private val onCheckNow: () -> Unit,
    private val onDismissIssues: () -> Unit,
    private val onRefreshInstalledApps: suspend () -> Unit,
    private val onUpdateCheckInterval: (Long) -> Unit,
    private val onUpdateWifiOnly: (Boolean) -> Unit,
    private val onUpdateWeeklyReminder: (Boolean) -> Unit,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    coroutineScope: CoroutineScope? = null,
) : ViewModel() {

    private val scope: CoroutineScope = coroutineScope ?: viewModelScope
    private val githubTokenState = MutableStateFlow<AsyncState<Boolean>>(AsyncState.Initial)
    private val isTokenActionInFlight = MutableStateFlow(false)
    private val inFlightActions = MutableStateFlow<Set<String>>(emptySet())
    private val dialogSubmitState = MutableStateFlow<DialogSubmitState>(DialogSubmitState.Idle)
    private val dismissedFailedCheckMessage = MutableStateFlow<String?>(null)

    private val _events = Channel<CompanionUiEvent>(Channel.BUFFERED)
    val events: Flow<CompanionUiEvent> = _events.receiveAsFlow()

    private val updatesStateFlow: Flow<AsyncState<List<AvailableUpdate>>> = availableUpdates
        .map<List<AvailableUpdate>, AsyncState<List<AvailableUpdate>>> { AsyncState.Success(it) }
        .onStart { emit(AsyncState.Loading()) }
        .catch { e -> emit(AsyncState.Error(e.message ?: "Failed to load updates")) }

    private val sourcesStateFlow: Flow<AsyncState<SourcesData>> = combine(fdroidRepos, gitApps) { repos, git ->
        SourcesData(fdroidRepos = repos, gitApps = git)
    }
        .map<SourcesData, AsyncState<SourcesData>> { AsyncState.Success(it) }
        .onStart { emit(AsyncState.Loading()) }
        .catch { e -> emit(AsyncState.Error(e.message ?: "Failed to load sources")) }

    private val installedAppsStateFlow: Flow<AsyncState<List<InstalledApp>>> = installedAppsScanState
        .map { scan ->
            when (scan) {
                InstalledAppsScanState.Initial -> AsyncState.Initial
                is InstalledAppsScanState.Loading -> AsyncState.Loading(scan.previousApps)
                is InstalledAppsScanState.Success -> AsyncState.Success(scan.apps)
                is InstalledAppsScanState.Error -> AsyncState.Error(scan.message, scan.previousApps)
            }
        }
        .catch { e -> emit(AsyncState.Error(e.message ?: "Failed to scan installed apps")) }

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

    private val sourcesSnapshotFlow: Flow<SourcesSnapshot> = combine(
        installedAppsStateFlow,
        fdroidMatchedSources,
        sourcesStateFlow,
        ignoredPackages.catch { emit(emptyList()) },
    ) { installedState, matched, sources, ignored ->
        SourcesSnapshot(
            installedAppsState = installedState,
            fdroidMatchedSources = matched,
            sourcesState = sources,
            ignoredPackages = ignored.toSet(),
        )
    }

    private val statusSnapshotFlow: Flow<StatusSnapshot> = combine(
        updatesStateFlow,
        resolvedCheckStatusFlow,
        settings,
        advancedProtectionStatus,
    ) { updatesState, checkStatus, currentSettings, aapm ->
        StatusSnapshot(
            updatesState = updatesState,
            updateCheckStatus = checkStatus,
            settings = currentSettings,
            advancedProtectionStatus = aapm,
        )
    }

    private val actionSnapshotFlow: Flow<ActionSnapshot> = combine(
        githubTokenState,
        isTokenActionInFlight,
        inFlightActions,
        dialogSubmitState,
    ) { tokenState, tokenBusy, pendingKeys, dialogState ->
        ActionSnapshot(
            githubTokenState = tokenState,
            isTokenActionInFlight = tokenBusy,
            inFlightActions = pendingKeys,
            dialogSubmitState = dialogState,
        )
    }

    val uiState: StateFlow<CompanionUiState> = combine(
        sourcesSnapshotFlow,
        statusSnapshotFlow,
        actionSnapshotFlow,
    ) { sources, status, actions ->
        CompanionUiState(
            updatesState = status.updatesState,
            updateCheckStatus = status.updateCheckStatus,
            installedAppsState = sources.installedAppsState,
            fdroidMatchedSources = sources.fdroidMatchedSources,
            sourcesState = sources.sourcesState,
            ignoredPackages = sources.ignoredPackages,
            settings = status.settings,
            advancedProtectionStatus = status.advancedProtectionStatus,
            githubTokenState = actions.githubTokenState,
            isTokenActionInFlight = actions.isTokenActionInFlight,
            inFlightActions = actions.inFlightActions,
            dialogSubmitState = actions.dialogSubmitState,
            companionVersionLabel = companionVersionLabel,
        )
    }.stateIn(
        scope = scope,
        started = SharingStarted.WhileSubscribed(STOP_TIMEOUT_MILLIS),
        initialValue = CompanionUiState(companionVersionLabel = companionVersionLabel),
    )

    init {
        loadGitHubTokenState()
    }

    private fun loadGitHubTokenState() {
        scope.launch(ioDispatcher) {
            githubTokenState.value = AsyncState.Loading(githubTokenState.value.dataOrNull)
            try {
                val hasToken = !tokenStore.readToken(TokenStore.ACCOUNT_GITHUB).isNullOrEmpty()
                githubTokenState.value = AsyncState.Success(hasToken)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                githubTokenState.value = AsyncState.Error(
                    message = e.message?.takeIf { it.isNotBlank() } ?: "Unable to read token from Keystore",
                    previousData = githubTokenState.value.dataOrNull,
                )
            }
        }
    }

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

    fun setPackageIgnored(packageName: String, ignored: Boolean) {
        runMutation(
            actionKey = CompanionActionKeys.ignorePackage(packageName),
            errorPrefix = if (ignored) "Failed to ignore package" else "Failed to unignore package",
        ) {
            sourceCoordinator.setPackageIgnored(packageName, ignored)
        }
    }

    fun refreshInstalledApps() {
        runMutation(
            actionKey = CompanionActionKeys.REFRESH_INSTALLED_APPS,
            errorPrefix = "Failed to scan installed apps",
        ) {
            onRefreshInstalledApps()
        }
    }

    fun resetDialogSubmitState() {
        dialogSubmitState.value = DialogSubmitState.Idle
    }

    fun linkGitRepo(installed: InstalledApp, input: String): String? {
        return when (val result = SourceInputValidator.validateGitRepo(repoInput = input, displayName = installed.appName)) {
            is GitRepoValidationResult.Invalid -> result.primaryError
            is GitRepoValidationResult.Valid -> {
                submitDialogAction("Failed to link repository") {
                    sourceCoordinator.linkInstalledAppToGitRepo(installed, result.input)
                }
                null
            }
        }
    }

    fun toggleFDroidRepo(id: String, enabled: Boolean) {
        runMutation(
            actionKey = CompanionActionKeys.toggleFDroidRepo(id),
            errorPrefix = "Failed to update F-Droid repository",
        ) {
            sourceCoordinator.setFDroidRepoEnabled(id, enabled)
        }
    }

    fun addFDroidRepo(name: String, url: String, fingerprint: String): String? {
        return when (val result = SourceInputValidator.validateFDroidRepo(name, url, fingerprint)) {
            is FDroidRepoValidationResult.Invalid -> result.errorMessage
            is FDroidRepoValidationResult.Valid -> {
                submitDialogAction("Failed to add F-Droid repository") {
                    sourceCoordinator.addFDroidRepo(result.input)
                }
                null
            }
        }
    }

    fun deleteFDroidRepo(repo: FDroidRepo) {
        runMutation(
            actionKey = CompanionActionKeys.deleteFDroidRepo(repo.id),
            errorPrefix = "Failed to remove ${repo.name}",
        ) {
            val removedUpdates = sourceCoordinator.deleteFDroidRepo(repo)
            _events.send(CompanionUiEvent.ShowUndoDeleteFDroidRepo(repo, removedUpdates))
        }
    }

    fun undoDeleteFDroidRepo(
        repo: FDroidRepo,
        removedUpdates: List<AvailableUpdate>,
    ) {
        runMutation(
            actionKey = CompanionActionKeys.deleteFDroidRepo(repo.id),
            errorPrefix = "Failed to restore ${repo.name}",
        ) {
            sourceCoordinator.restoreFDroidRepo(repo, removedUpdates)
        }
    }

    fun toggleGitApp(id: String, enabled: Boolean) {
        runMutation(
            actionKey = CompanionActionKeys.toggleGitApp(id),
            errorPrefix = "Failed to update Git repository",
        ) {
            sourceCoordinator.setGitReleaseAppEnabled(id, enabled)
        }
    }

    fun addGitRepo(
        input: String,
        displayName: String,
        regex: String?,
        includePrereleases: Boolean,
    ): String? {
        return when (val result = SourceInputValidator.validateGitRepo(input, displayName, regex, includePrereleases)) {
            is GitRepoValidationResult.Invalid -> result.primaryError
            is GitRepoValidationResult.Valid -> {
                submitDialogAction("Failed to add Git repository") {
                    sourceCoordinator.addGitRepo(result.input)
                }
                null
            }
        }
    }

    fun deleteGitApp(app: GitReleaseApp) {
        runMutation(
            actionKey = CompanionActionKeys.deleteGitApp(app.id),
            errorPrefix = "Failed to remove ${app.displayName}",
        ) {
            val removedUpdates = sourceCoordinator.deleteGitReleaseApp(app)
            _events.send(CompanionUiEvent.ShowUndoDeleteGitApp(app, removedUpdates))
        }
    }

    fun undoDeleteGitApp(
        app: GitReleaseApp,
        removedUpdates: List<AvailableUpdate>,
    ) {
        runMutation(
            actionKey = CompanionActionKeys.deleteGitApp(app.id),
            errorPrefix = "Failed to restore ${app.displayName}",
        ) {
            sourceCoordinator.restoreGitReleaseApp(app, removedUpdates)
        }
    }

    fun setCheckIntervalHours(hours: Long) {
        try {
            onUpdateCheckInterval(hours)
        } catch (e: Exception) {
            emitError("Failed to update check schedule", e)
        }
    }

    fun setWifiOnly(wifiOnly: Boolean) {
        try {
            onUpdateWifiOnly(wifiOnly)
        } catch (e: Exception) {
            emitError("Failed to update network preference", e)
        }
    }

    fun setWeeklyReminderEnabled(enabled: Boolean) {
        try {
            onUpdateWeeklyReminder(enabled)
        } catch (e: Exception) {
            emitError("Failed to update reminder preference", e)
        }
    }

    fun saveGitHubToken(token: String) {
        if (isTokenActionInFlight.value) return
        isTokenActionInFlight.value = true
        scope.launch(ioDispatcher) {
            val previous = githubTokenState.value.dataOrNull
            try {
                tokenStore.saveToken(TokenStore.ACCOUNT_GITHUB, token)
                val hasToken = !tokenStore.readToken(TokenStore.ACCOUNT_GITHUB).isNullOrEmpty()
                githubTokenState.value = AsyncState.Success(hasToken)
                _events.send(CompanionUiEvent.TokenSaved)
                _events.send(CompanionUiEvent.ShowMessage("GitHub token saved"))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val reason = e.message?.takeIf { it.isNotBlank() } ?: "Keystore error"
                githubTokenState.value = AsyncState.Error("Failed to save token: $reason", previousData = previous)
                _events.send(CompanionUiEvent.ShowMessage("Failed to save token: $reason"))
            } finally {
                isTokenActionInFlight.value = false
            }
        }
    }

    fun clearGitHubToken() {
        if (isTokenActionInFlight.value) return
        isTokenActionInFlight.value = true
        scope.launch(ioDispatcher) {
            val previous = githubTokenState.value.dataOrNull
            try {
                tokenStore.deleteToken(TokenStore.ACCOUNT_GITHUB)
                githubTokenState.value = AsyncState.Success(false)
                _events.send(CompanionUiEvent.ShowMessage("GitHub token removed"))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val reason = e.message?.takeIf { it.isNotBlank() } ?: "Keystore error"
                githubTokenState.value = AsyncState.Error("Failed to remove token: $reason", previousData = previous)
                _events.send(CompanionUiEvent.ShowMessage("Failed to remove token: $reason"))
            } finally {
                isTokenActionInFlight.value = false
            }
        }
    }

    private fun runMutation(
        actionKey: String,
        errorPrefix: String,
        block: suspend () -> Unit,
    ) {
        if (actionKey in inFlightActions.value) return
        inFlightActions.update { it + actionKey }
        scope.launch(ioDispatcher) {
            try {
                block()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val detail = e.message?.takeIf { it.isNotBlank() } ?: "Unexpected error"
                _events.send(CompanionUiEvent.ShowMessage("$errorPrefix: $detail"))
            } finally {
                inFlightActions.update { it - actionKey }
            }
        }
    }

    private fun submitDialogAction(
        errorPrefix: String,
        block: suspend () -> Unit,
    ) {
        if (dialogSubmitState.value is DialogSubmitState.Submitting) return
        dialogSubmitState.value = DialogSubmitState.Submitting
        scope.launch(ioDispatcher) {
            try {
                block()
                dialogSubmitState.value = DialogSubmitState.Succeeded
            } catch (e: CancellationException) {
                dialogSubmitState.value = DialogSubmitState.Idle
                throw e
            } catch (e: Exception) {
                val detail = e.message?.takeIf { it.isNotBlank() } ?: "Unexpected error"
                dialogSubmitState.value = DialogSubmitState.Failed("$errorPrefix: $detail")
            }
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
                    installedAppsScanState = container.packageReconciliationCoordinator.scanState,
                    fdroidMatchedSources = container.packageReconciliationCoordinator.fdroidMatchedSources,
                    fdroidRepos = container.repository.fdroidRepos,
                    gitApps = container.repository.gitReleaseApps,
                    ignoredPackages = container.repository.ignoredPackages,
                    settings = container.preferences.settings,
                    advancedProtectionStatus = container.advancedProtectionMonitor.status,
                    sourceCoordinator = container.sourceManagementCoordinator,
                    tokenStore = container.tokenStore,
                    companionVersionLabel = container.companionVersionLabel,
                    onCheckNow = { container.workScheduler.enqueueImmediateCheck(wifiOnly = false) },
                    onDismissIssues = { container.preferences.recordLastCheckIssues(emptyList()) },
                    onRefreshInstalledApps = {
                        container.packageReconciliationCoordinator.refreshInstalledAppsAndSources()
                    },
                    onUpdateCheckInterval = { hours ->
                        container.preferences.setCheckIntervalHours(hours)
                        container.workScheduler.schedulePeriodicCheck(
                            settings = container.preferences.settings.value,
                            replaceExisting = true,
                        )
                    },
                    onUpdateWifiOnly = { wifiOnly ->
                        container.preferences.setWifiOnly(wifiOnly)
                        container.workScheduler.schedulePeriodicCheck(
                            settings = container.preferences.settings.value,
                            replaceExisting = true,
                        )
                    },
                    onUpdateWeeklyReminder = { enabled ->
                        container.preferences.setWeeklyReminderEnabled(enabled)
                    },
                )
            }
        }
    }
}
