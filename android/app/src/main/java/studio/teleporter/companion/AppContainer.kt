package studio.teleporter.companion

import android.content.Context
import androidx.room.withTransaction
import java.io.File
import java.util.concurrent.TimeUnit
import okhttp3.OkHttpClient
import studio.teleporter.companion.data.db.CompanionDatabase
import studio.teleporter.companion.data.db.CompanionPreferences
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.network.OkHttpFDroidClient
import studio.teleporter.companion.data.network.OkHttpGitHttpClient
import studio.teleporter.companion.data.scanner.AdvancedProtectionMonitor
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus
import studio.teleporter.companion.data.scanner.PackageScanner
import studio.teleporter.companion.data.security.KeystoreTokenStore
import studio.teleporter.companion.domain.PackageReconciliationCoordinator
import studio.teleporter.companion.domain.engine.FDroidSourceMatcher
import studio.teleporter.companion.domain.engine.UpdateCheckEngine
import studio.teleporter.companion.fdroid.FDroidRepoChecker
import studio.teleporter.companion.fdroid.FDroidSnapshotStore
import studio.teleporter.companion.fdroid.FileFDroidSnapshotStore
import studio.teleporter.companion.gitreleases.GitReleaseChecker
import studio.teleporter.companion.notifications.UpdateNotificationManager
import studio.teleporter.companion.sync.SyncRequestHandler
import studio.teleporter.companion.sync.SyncSocketServer
import studio.teleporter.companion.ui.AppIconLoader
import studio.teleporter.companion.ui.PackageManagerAppIconLoader
import studio.teleporter.companion.worker.UpdateWorkScheduler

class AppContainer(context: Context) {
    private val appContext = context.applicationContext
    private val database: CompanionDatabase = CompanionDatabase.open(appContext)

    val httpClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(HTTP_CONNECT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        .readTimeout(HTTP_READ_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        .writeTimeout(HTTP_WRITE_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        .callTimeout(HTTP_CALL_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        .followSslRedirects(false)
        .addNetworkInterceptor { chain ->
            val request = chain.request()
            val response = chain.proceed(request)
            // Block any redirect that attempts to carry sensitive auth headers across hosts.
            val location = response.header("Location")
            if (response.isRedirect && location != null &&
                (request.header("PRIVATE-TOKEN") != null || request.header("Authorization") != null)
            ) {
                val targetHost = request.url.resolve(location)?.host
                if (targetHost != null && !targetHost.equals(request.url.host, ignoreCase = true)) {
                    throw java.io.IOException("Blocked cross-host redirect for authenticated request")
                }
            }
            response
        }
        .build()

    val preferences: CompanionPreferences = CompanionPreferences(appContext)
    val repository: CompanionRepository = CompanionRepository(
        dao = database.dao(),
        readConfigUpdatedAt = preferences::readConfigUpdatedAt,
        recordConfigUpdatedAt = preferences::recordConfigUpdatedAt,
        inTransaction = { block -> database.withTransaction { block() } },
    )
    val tokenStore: KeystoreTokenStore = KeystoreTokenStore(appContext)
    val workScheduler: UpdateWorkScheduler = UpdateWorkScheduler(appContext)
    val packageScanner: PackageScanner = PackageScanner(appContext)
    val appIconLoader: AppIconLoader = PackageManagerAppIconLoader(appContext)
    val advancedProtectionMonitor: AdvancedProtectionMonitor = AdvancedProtectionMonitor(appContext)
    val notificationManager: UpdateNotificationManager = UpdateNotificationManager(appContext, preferences)
    val snapshotStore: FDroidSnapshotStore = FileFDroidSnapshotStore(File(appContext.cacheDir, "fdroid"))
    val updateCheckEngine: UpdateCheckEngine = UpdateCheckEngine(
        fdroidChecker = FDroidRepoChecker(httpClient = OkHttpFDroidClient(client = httpClient)),
        gitChecker = GitReleaseChecker(
            httpClient = OkHttpGitHttpClient(client = httpClient),
            tokenStore = tokenStore,
            userAgent = "TeleporterCompanion/${BuildConfig.VERSION_NAME}",
        ),
        snapshotStore = snapshotStore,
    )
    val packageReconciliationCoordinator: PackageReconciliationCoordinator = PackageReconciliationCoordinator(
        repository = repository,
        scanInstalledApps = packageScanner::scanInstalledApps,
        inspectPackage = packageScanner::inspectPackage,
        resolveFDroidMatchedRepos = { repos, apps, updates ->
            FDroidSourceMatcher.resolveMatchedRepos(
                fdroidRepos = repos,
                installedApps = apps,
                availableUpdates = updates,
                readSnapshotJson = { repoId -> snapshotStore.read(repoId)?.filteredIndexV2Json },
            )
        },
        hasActiveNotificationHistory = { preferences.readNotificationHistory().lastNotifiedDigest != null },
        refreshNotifications = notificationManager::refreshAfterPackageChange,
        cancelNotification = notificationManager::cancel,
        onPackageChanged = appIconLoader::evict,
    )
    val syncRequestHandler: SyncRequestHandler = SyncRequestHandler(
        repository = repository,
        readCompanionVersionCode = {
            runCatching {
                appContext.packageManager.getPackageInfo(appContext.packageName, 0).longVersionCode
            }.getOrDefault(1L)
        },
        isAdvancedProtectionEnabled = {
            advancedProtectionMonitor.refresh() == AdvancedProtectionStatus.ENABLED
        },
        reconcileAndRefreshInstalledApps = { packageReconciliationCoordinator.reconcilePendingUpdates() },
        refreshFDroidMatchedSources = { packageReconciliationCoordinator.refreshFDroidMatchedSources() },
        refreshNotifications = notificationManager::refreshAfterPackageChange,
        recordLastMacSync = preferences::recordLastMacSync,
    )
    val syncSocketServer: SyncSocketServer = SyncSocketServer(
        handler = syncRequestHandler::handle,
    )
    val companionVersionLabel: String by lazy {
        runCatching {
            val info = appContext.packageManager.getPackageInfo(appContext.packageName, 0)
            "v${info.versionName ?: BuildConfig.VERSION_NAME} (${info.longVersionCode})"
        }.getOrDefault("v${BuildConfig.VERSION_NAME}")
    }

    companion object {
        private const val HTTP_CONNECT_TIMEOUT_SECONDS = 15L
        private const val HTTP_READ_TIMEOUT_SECONDS = 30L
        private const val HTTP_WRITE_TIMEOUT_SECONDS = 15L
        private const val HTTP_CALL_TIMEOUT_SECONDS = 120L
    }
}
