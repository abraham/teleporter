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
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionSettings
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.gitreleases.KeystoreTokenStore
import studio.teleporter.companion.data.gitreleases.TokenStore
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.domain.FDroidRepoValidationResult
import studio.teleporter.companion.domain.GitRepoValidationResult
import studio.teleporter.companion.domain.SourceInputValidator
import studio.teleporter.companion.domain.SourceManagementCoordinator

data class CompanionUiState(
    val updates: List<AvailableUpdateEntity> = emptyList(),
    val isCheckingNow: Boolean = false,
    val installedApps: List<InstalledAppInfo> = emptyList(),
    val fdroidMatchedSources: Map<String, String> = emptyMap(),
    val fdroidRepos: List<FDroidRepoEntity> = emptyList(),
    val gitApps: List<GitReleaseAppEntity> = emptyList(),
    val ignoredPackages: Set<String> = emptySet(),
    val settings: CompanionSettings = CompanionSettings(),
    val advancedProtectionStatus: AdvancedProtectionStatus = AdvancedProtectionStatus.UNAVAILABLE,
    val hasGitHubToken: Boolean = false,
    val companionVersionLabel: String = "",
)

sealed class CompanionUiEvent {
    data class ShowMessage(val message: String) : CompanionUiEvent()
    data class ShowUndoDeleteFDroidRepo(
        val repo: FDroidRepoEntity,
        val removedUpdates: List<AvailableUpdateEntity>,
    ) : CompanionUiEvent()
    data class ShowUndoDeleteGitApp(
        val app: GitReleaseAppEntity,
        val removedUpdates: List<AvailableUpdateEntity>,
    ) : CompanionUiEvent()
}

private data class SourcesSnapshot(
    val installedApps: List<InstalledAppInfo>,
    val fdroidMatchedSources: Map<String, String>,
    val fdroidRepos: List<FDroidRepoEntity>,
    val gitApps: List<GitReleaseAppEntity>,
    val ignoredPackages: Set<String>,
)

private data class StatusSnapshot(
    val updates: List<AvailableUpdateEntity>,
    val isCheckingNow: Boolean,
    val settings: CompanionSettings,
    val advancedProtectionStatus: AdvancedProtectionStatus,
    val hasGitHubToken: Boolean,
)

class CompanionViewModel(
    availableUpdates: Flow<List<AvailableUpdateEntity>>,
    isCheckingNow: Flow<Boolean>,
    installedApps: Flow<List<InstalledAppInfo>>,
    fdroidMatchedSources: Flow<Map<String, String>>,
    fdroidRepos: Flow<List<FDroidRepoEntity>>,
    gitApps: Flow<List<GitReleaseAppEntity>>,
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
            hasGitHubToken.value = !tokenStore.readToken(KeystoreTokenStore.ACCOUNT_GITHUB).isNullOrEmpty()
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

    fun linkGitRepo(installed: InstalledAppInfo, input: String): String? {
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

    fun deleteFDroidRepo(repo: FDroidRepoEntity) {
        scope.launch(ioDispatcher) {
            val removedUpdates = sourceCoordinator.deleteFDroidRepo(repo)
            _events.send(CompanionUiEvent.ShowUndoDeleteFDroidRepo(repo, removedUpdates))
        }
    }

    fun undoDeleteFDroidRepo(
        repo: FDroidRepoEntity,
        removedUpdates: List<AvailableUpdateEntity>,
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

    fun deleteGitApp(app: GitReleaseAppEntity) {
        scope.launch(ioDispatcher) {
            val removedUpdates = sourceCoordinator.deleteGitReleaseApp(app)
            _events.send(CompanionUiEvent.ShowUndoDeleteGitApp(app, removedUpdates))
        }
    }

    fun undoDeleteGitApp(
        app: GitReleaseAppEntity,
        removedUpdates: List<AvailableUpdateEntity>,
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
                tokenStore.saveToken(KeystoreTokenStore.ACCOUNT_GITHUB, token)
            }
            if (saved.isSuccess) {
                hasGitHubToken.value = !tokenStore.readToken(KeystoreTokenStore.ACCOUNT_GITHUB).isNullOrEmpty()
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
            tokenStore.deleteToken(KeystoreTokenStore.ACCOUNT_GITHUB)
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
