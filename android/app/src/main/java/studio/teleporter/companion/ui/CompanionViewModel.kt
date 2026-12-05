package studio.teleporter.companion.ui

import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import studio.teleporter.companion.AppContainer
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.domain.SourceManagementCoordinator
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.domain.model.TokenStore
import studio.teleporter.companion.domain.validation.FDroidRepoValidationResult
import studio.teleporter.companion.domain.validation.GitRepoValidationResult
import studio.teleporter.companion.domain.validation.SourceInputValidator

data class CompanionUiState(
    val updates: List<AvailableUpdate> = emptyList(),
    val isCheckingNow: Boolean = false,
    val installedApps: List<InstalledApp> = emptyList(),
    val fdroidMatchedSources: Map<String, String> = emptyMap(),
    val fdroidRepos: List<FDroidRepo> = emptyList(),
    val gitApps: List<GitReleaseApp> = emptyList(),
    val ignoredPackages: Set<String> = emptySet(),
    val settings: CompanionSettings = CompanionSettings(),
    val advancedProtectionStatus: AdvancedProtectionStatus = AdvancedProtectionStatus.UNAVAILABLE,
    val hasGitHubToken: Boolean = false,
    val companionVersionLabel: String = "",
)

sealed class CompanionUiEvent {
    data class ShowMessage(val message: String) : CompanionUiEvent()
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
    val installedApps: List<InstalledApp>,
    val fdroidMatchedSources: Map<String, String>,
    val fdroidRepos: List<FDroidRepo>,
    val gitApps: List<GitReleaseApp>,
    val ignoredPackages: Set<String>,
)

private data class StatusSnapshot(
    val updates: List<AvailableUpdate>,
    val isCheckingNow: Boolean,
    val settings: CompanionSettings,
    val advancedProtectionStatus: AdvancedProtectionStatus,
    val hasGitHubToken: Boolean,
)

class CompanionViewModel(
    availableUpdates: Flow<List<AvailableUpdate>>,
    isCheckingNow: Flow<Boolean>,
    installedApps: Flow<List<InstalledApp>>,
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
    private val hasGitHubToken = MutableStateFlow(false)

    private val _events = Channel<CompanionUiEvent>(Channel.BUFFERED)
    val events: Flow<CompanionUiEvent> = _events.receiveAsFlow()

    private val sourcesFlow: Flow<SourcesSnapshot> = combine(
        installedApps,
        fdroidMatchedSources,
        fdroidRepos,
        gitApps,
        ignoredPackages,
    ) { installed, matched, repos, git, ignored ->
        SourcesSnapshot(
            installedApps = installed,
            fdroidMatchedSources = matched,
            fdroidRepos = repos,
            gitApps = git,
            ignoredPackages = ignored.toSet(),
        )
    }

    private val statusFlow: Flow<StatusSnapshot> = combine(
        availableUpdates,
        isCheckingNow,
        settings,
        advancedProtectionStatus,
        hasGitHubToken,
    ) { updates, checking, currentSettings, aapm, hasToken ->
        StatusSnapshot(
            updates = updates,
            isCheckingNow = checking,
            settings = currentSettings,
            advancedProtectionStatus = aapm,
            hasGitHubToken = hasToken,
        )
    }

    val uiState: StateFlow<CompanionUiState> = combine(sourcesFlow, statusFlow) { sources, status ->
        CompanionUiState(
            updates = status.updates,
            isCheckingNow = status.isCheckingNow,
            installedApps = sources.installedApps,
            fdroidMatchedSources = sources.fdroidMatchedSources,
            fdroidRepos = sources.fdroidRepos,
            gitApps = sources.gitApps,
            ignoredPackages = sources.ignoredPackages,
            settings = status.settings,
            advancedProtectionStatus = status.advancedProtectionStatus,
            hasGitHubToken = status.hasGitHubToken,
            companionVersionLabel = companionVersionLabel,
        )
    }.stateIn(
        scope = scope,
        started = SharingStarted.WhileSubscribed(STOP_TIMEOUT_MILLIS),
        initialValue = CompanionUiState(companionVersionLabel = companionVersionLabel),
    )

    init {
        scope.launch(ioDispatcher) {
            hasGitHubToken.value = !tokenStore.readToken(TokenStore.ACCOUNT_GITHUB).isNullOrEmpty()
        }
    }

    fun checkForUpdatesNow() {
        onCheckNow()
    }

    fun dismissLastCheckIssues() {
        onDismissIssues()
    }

    fun setPackageIgnored(packageName: String, ignored: Boolean) {
        scope.launch(ioDispatcher) {
            sourceCoordinator.setPackageIgnored(packageName, ignored)
        }
    }

    fun refreshInstalledApps() {
        scope.launch(ioDispatcher) {
            onRefreshInstalledApps()
        }
    }

    fun linkGitRepo(installed: InstalledApp, input: String): String? {
        return when (val result = SourceInputValidator.validateGitRepo(repoInput = input, displayName = installed.appName)) {
            is GitRepoValidationResult.Invalid -> result.primaryError
            is GitRepoValidationResult.Valid -> {
                scope.launch(ioDispatcher) {
                    sourceCoordinator.linkInstalledAppToGitRepo(installed, result.input)
                }
                null
            }
        }
    }

    fun toggleFDroidRepo(id: String, enabled: Boolean) {
        scope.launch(ioDispatcher) {
            sourceCoordinator.setFDroidRepoEnabled(id, enabled)
        }
    }

    fun addFDroidRepo(name: String, url: String, fingerprint: String): String? {
        return when (val result = SourceInputValidator.validateFDroidRepo(name, url, fingerprint)) {
            is FDroidRepoValidationResult.Invalid -> result.errorMessage
            is FDroidRepoValidationResult.Valid -> {
                scope.launch(ioDispatcher) {
                    sourceCoordinator.addFDroidRepo(result.input)
                }
                null
            }
        }
    }

    fun deleteFDroidRepo(repo: FDroidRepo) {
        scope.launch(ioDispatcher) {
            val removedUpdates = sourceCoordinator.deleteFDroidRepo(repo)
            _events.send(CompanionUiEvent.ShowUndoDeleteFDroidRepo(repo, removedUpdates))
        }
    }

    fun undoDeleteFDroidRepo(
        repo: FDroidRepo,
        removedUpdates: List<AvailableUpdate>,
    ) {
        scope.launch(ioDispatcher) {
            sourceCoordinator.restoreFDroidRepo(repo, removedUpdates)
        }
    }

    fun toggleGitApp(id: String, enabled: Boolean) {
        scope.launch(ioDispatcher) {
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
                scope.launch(ioDispatcher) {
                    sourceCoordinator.addGitRepo(result.input)
                }
                null
            }
        }
    }

    fun deleteGitApp(app: GitReleaseApp) {
        scope.launch(ioDispatcher) {
            val removedUpdates = sourceCoordinator.deleteGitReleaseApp(app)
            _events.send(CompanionUiEvent.ShowUndoDeleteGitApp(app, removedUpdates))
        }
    }

    fun undoDeleteGitApp(
        app: GitReleaseApp,
        removedUpdates: List<AvailableUpdate>,
    ) {
        scope.launch(ioDispatcher) {
            sourceCoordinator.restoreGitReleaseApp(app, removedUpdates)
        }
    }

    fun setCheckIntervalHours(hours: Long) {
        onUpdateCheckInterval(hours)
    }

    fun setWifiOnly(wifiOnly: Boolean) {
        onUpdateWifiOnly(wifiOnly)
    }

    fun setWeeklyReminderEnabled(enabled: Boolean) {
        onUpdateWeeklyReminder(enabled)
    }

    fun saveGitHubToken(token: String) {
        scope.launch(ioDispatcher) {
            val saved = runCatching {
                tokenStore.saveToken(TokenStore.ACCOUNT_GITHUB, token)
            }
            if (saved.isSuccess) {
                hasGitHubToken.value = !tokenStore.readToken(TokenStore.ACCOUNT_GITHUB).isNullOrEmpty()
                _events.send(CompanionUiEvent.ShowMessage("GitHub token saved"))
            } else {
                _events.send(
                    CompanionUiEvent.ShowMessage(
                        "Failed to save token: ${saved.exceptionOrNull()?.message ?: "Keystore error"}"
                    )
                )
            }
        }
    }

    fun clearGitHubToken() {
        scope.launch(ioDispatcher) {
            tokenStore.deleteToken(TokenStore.ACCOUNT_GITHUB)
            hasGitHubToken.value = false
            _events.send(CompanionUiEvent.ShowMessage("GitHub token removed"))
        }
    }

    companion object {
        private const val STOP_TIMEOUT_MILLIS = 5_000L

        fun factory(container: AppContainer): ViewModelProvider.Factory = viewModelFactory {
            initializer {
                CompanionViewModel(
                    availableUpdates = container.repository.availableUpdates,
                    isCheckingNow = container.workScheduler.observeManualCheckRunning(),
                    installedApps = container.packageReconciliationCoordinator.installedApps,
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
                        val scanned = container.packageReconciliationCoordinator.refreshInstalledApps()
                        container.packageReconciliationCoordinator.refreshFDroidMatchedSources(scanned)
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
