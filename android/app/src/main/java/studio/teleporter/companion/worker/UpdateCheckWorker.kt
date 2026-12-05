package studio.teleporter.companion.worker

import android.content.Context
import android.os.Build
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import studio.teleporter.companion.TeleporterApplication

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
        val dao = container.database.dao()

        container.repository.seedDefaultsIfEmpty()

        val installedApps = container.refreshInstalledApps()
        val fdroidRepos = dao.getFDroidRepos()
        val gitApps = dao.getGitReleaseApps()
        val ignored = dao.getIgnoredPackages().toSet()
        val pinned = dao.getPinnedSources().associate { it.packageName to it.sourceId }

        val existingUpdates = dao.getAvailableUpdates()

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

        for (fdroidUpdate in outcome.fdroidSyncUpdates) {
            dao.updateFDroidSyncState(fdroidUpdate.repoId, fdroidUpdate.timestamp, now)
        }
        for (gitUpdate in outcome.gitCacheUpdates) {
            dao.updateGitReleaseCache(
                id = gitUpdate.appId,
                etag = gitUpdate.etag,
                releaseId = gitUpdate.releaseId,
                releaseTag = gitUpdate.releaseTag,
                releaseNotes = gitUpdate.releaseNotes,
                clearCachedRelease = gitUpdate.clearCachedRelease,
                checkedAt = now,
            )
        }

        outcome.latestGitHubRateLimit?.let { rl ->
            container.preferences.recordGitHubRateLimit(rl.remaining, rl.limit)
        }

        dao.replaceAvailableUpdates(outcome.availableUpdates)
        container.refreshFDroidMatchedSources()
        container.preferences.recordLastCheck(now, outcome.sourceIssues)
        container.notificationManager.notifyIfNeeded(outcome.availableUpdates, now)

        return Result.success()
    }
}
