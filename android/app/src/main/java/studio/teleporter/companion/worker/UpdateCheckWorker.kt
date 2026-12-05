package studio.teleporter.companion.worker

import android.content.Context
import android.os.Build
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import studio.teleporter.companion.TeleporterApplication
import studio.teleporter.companion.data.db.FDroidSyncStateUpdate
import studio.teleporter.companion.data.db.GitReleaseCacheUpdate

/**
 * Daily background update checker scheduled via WorkManager.
 * Never downloads or attempts to install APKs on-device; only inspects metadata and posts grouped update notifications.
 */
class UpdateCheckWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        val app = applicationContext as? TeleporterApplication ?: return Result.failure()
        val container = app.container
        val repository = container.repository
        val reconciliation = container.packageReconciliationCoordinator

        repository.seedDefaultsIfEmpty()

        val installedApps = reconciliation.refreshInstalledApps()
        val fdroidRepos = repository.getFDroidRepos()
        val gitApps = repository.getGitReleaseApps()
        val ignored = repository.getIgnoredPackages().toSet()
        val pinned = repository.getPinnedSources()
        val existingUpdates = repository.getAvailableUpdates()

        val now = System.currentTimeMillis()
        val outcome = container.updateCheckEngine.runCheck(
            installedApps = installedApps,
            deviceSdk = Build.VERSION.SDK_INT,
            supportedAbis = Build.SUPPORTED_ABIS.toList(),
            fdroidRepos = fdroidRepos,
            gitApps = gitApps,
            ignoredPackages = ignored,
            pinnedSources = pinned,
            existingUpdates = existingUpdates,
            nowEpochMillis = now,
        )

        if (outcome.sourcesAttempted > 0 && outcome.sourcesFailed == outcome.sourcesAttempted) {
            container.preferences.recordLastCheckIssues(outcome.sourceIssues)
            return Result.retry()
        }

        repository.applyUpdateCheckResult(
            fdroidSyncUpdates = outcome.fdroidSyncUpdates.map {
                FDroidSyncStateUpdate(repoId = it.repoId, timestamp = it.timestamp)
            },
            gitCacheUpdates = outcome.gitCacheUpdates.map {
                GitReleaseCacheUpdate(
                    appId = it.appId,
                    etag = it.etag,
                    releaseId = it.releaseId,
                    releaseTag = it.releaseTag,
                    releaseNotes = it.releaseNotes,
                    clearCachedRelease = it.clearCachedRelease,
                )
            },
            availableUpdates = outcome.availableUpdates,
            checkedAt = now,
        )

        outcome.latestGitHubRateLimit?.let { rl ->
            container.preferences.recordGitHubRateLimit(rl.remaining, rl.limit)
        }

        reconciliation.refreshFDroidMatchedSources(installedApps)
        container.preferences.recordLastCheck(now, outcome.sourceIssues)
        container.notificationManager.notifyIfNeeded(outcome.availableUpdates, now)

        return Result.success()
    }
}
