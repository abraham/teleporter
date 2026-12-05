package studio.teleporter.companion.domain.engine

import kotlinx.coroutines.CancellationException
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.fdroid.FDroidCheckState
import studio.teleporter.companion.fdroid.FDroidException
import studio.teleporter.companion.fdroid.FDroidFilteredIndex
import studio.teleporter.companion.fdroid.FDroidRepoChecker
import studio.teleporter.companion.fdroid.FDroidSnapshotStore
import studio.teleporter.companion.fdroid.FDroidStreamingParsers
import studio.teleporter.companion.fdroid.FDroidSyncOutcome
import studio.teleporter.companion.gitreleases.GitRateLimitInfo
import studio.teleporter.companion.gitreleases.GitReleaseCheckResult
import studio.teleporter.companion.gitreleases.GitReleaseChecker
import studio.teleporter.companion.gitreleases.GitReleaseException
import studio.teleporter.companion.gitreleases.GitUpdateEvaluation

data class GitCacheUpdate(
    val appId: String,
    val etag: String?,
    val releaseId: String?,
    val releaseTag: String?,
    val releaseNotes: String?,
    val clearCachedRelease: Boolean = false,
)

data class FDroidSyncUpdate(
    val repoId: String,
    val timestamp: Long,
)

data class UpdateCheckRunResult(
    val availableUpdates: List<AvailableUpdate>,
    val fdroidSyncUpdates: List<FDroidSyncUpdate>,
    val gitCacheUpdates: List<GitCacheUpdate>,
    val failedSourceIds: Set<String> = emptySet(),
    val latestGitHubRateLimit: GitRateLimitInfo? = null,
    val sourcesAttempted: Int,
    val sourcesFailed: Int,
    val sourceIssues: List<String> = emptyList(),
)

/**
 * Pure orchestration engine comparing installed packages against synced F-Droid repos and tracked
 * GitHub/GitLab/Gitea repos without downloading APKs.
 */
class UpdateCheckEngine(
    private val fdroidChecker: FDroidRepoChecker,
    private val gitChecker: GitReleaseChecker,
    private val snapshotStore: FDroidSnapshotStore? = null,
) {
    suspend fun runCheck(
        installedApps: List<InstalledApp>,
        deviceSdk: Int,
        supportedAbis: List<String>,
        fdroidRepos: List<FDroidRepo>,
        gitApps: List<GitReleaseApp>,
        ignoredPackages: Set<String>,
        pinnedSources: Map<String, String>,
        existingUpdates: List<AvailableUpdate> = emptyList(),
        nowEpochMillis: Long = System.currentTimeMillis(),
    ): UpdateCheckRunResult {
        val installedByPkg = installedApps
            .filter { !it.isDisabled && it.packageName !in ignoredPackages }
            .associateBy { it.packageName }
        if (installedByPkg.isEmpty()) {
            return UpdateCheckRunResult(emptyList(), emptyList(), emptyList(), emptySet(), null, 0, 0)
        }

        val installedPkgNames = installedByPkg.keys
        val enabledFDroidRepos = fdroidRepos.filter { it.enabled }.sortedBy { it.priority }
        val enabledGitApps = gitApps.filter { it.enabled && it.pinnedPackageName != null && it.pinnedPackageName in installedByPkg }

        var attempted = 0
        var failed = 0
        val failedSourceIds = linkedSetOf<String>()
        val sourceIssues = mutableListOf<String>()
        var latestGitHubRateLimit: GitRateLimitInfo? = null

        // 1. Check enabled F-Droid repositories (streaming & filtered to installedPkgNames).
        val fdroidIndexes = LinkedHashMap<String, Pair<FDroidRepo, FDroidFilteredIndex>>()
        val fdroidSyncUpdates = mutableListOf<FDroidSyncUpdate>()

        for (repo in enabledFDroidRepos) {
            attempted += 1
            val prev = snapshotStore?.read(repo.id)
                ?: repo.lastTimestamp?.let { FDroidCheckState(timestamp = it) }
            try {
                when (val outcome = fdroidChecker.check(repo, installedPkgNames, prev)) {
                    is FDroidSyncOutcome.NotModified -> {
                        val cachedJson = prev?.filteredIndexV2Json
                        if (cachedJson != null) {
                            val decoded = FDroidStreamingParsers.decodeV2FromJsonObject(cachedJson)
                            fdroidIndexes[repo.id] = repo to decoded
                        }
                    }
                    is FDroidSyncOutcome.Updated -> {
                        fdroidIndexes[repo.id] = repo to outcome.index
                        fdroidSyncUpdates.add(FDroidSyncUpdate(repo.id, outcome.index.timestamp))
                        snapshotStore?.write(
                            repo.id,
                            FDroidCheckState(
                                timestamp = outcome.index.timestamp,
                                filteredIndexV2Json = outcome.filteredIndexV2Json,
                                coveredPackages = outcome.coveredPackages,
                            ),
                        )
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failed += 1
                failedSourceIds.add(repo.id)
                sourceIssues.add("${repo.name}: ${describeSourceError(e)}")
            }
        }

        // 2. Check enabled Git release apps whose pinnedPackageName is installed.
        val gitUpdatesByPkg = LinkedHashMap<String, AvailableUpdate>()
        val gitCacheUpdates = mutableListOf<GitCacheUpdate>()

        for (gitApp in enabledGitApps) {
            val pkgName = gitApp.pinnedPackageName ?: continue
            val pinnedSource = pinnedSources[pkgName]
            if (pinnedSource != null && pinnedSource != gitApp.id) continue
            val installed = installedByPkg[pkgName] ?: continue

            attempted += 1
            try {
                when (val result = gitChecker.fetchReleases(gitApp, etag = gitApp.etag)) {
                    is GitReleaseCheckResult.NotModified -> {
                        if (gitApp.provider == GitProvider.GITHUB && result.rateLimit != null) {
                            latestGitHubRateLimit = result.rateLimit
                        }
                        gitCacheUpdates.add(GitCacheUpdate(gitApp.id, result.etag, null, null, null))
                        // Only cached releases that previously matched a compatible APK are persisted here.
                        val cachedTag = gitApp.latestReleaseTag
                        val cachedId = gitApp.latestReleaseId
                        if (cachedTag != null && cachedId != null) {
                            val eval = GitUpdateEvaluator.evaluateVersionAndSigner(
                                app = gitApp,
                                installed = installed,
                                candidateReleaseId = cachedId,
                                candidateTagName = cachedTag,
                            )
                            if (eval is GitCachedUpdateEvaluation.UpdateAvailable) {
                                gitUpdatesByPkg[pkgName] = AvailableUpdate(
                                    packageName = pkgName,
                                    appName = gitApp.displayName,
                                    sourceId = gitApp.id,
                                    sourceLabel = formatGitSourceLabel(gitApp),
                                    installedVersionName = installed.versionName,
                                    installedVersionCode = installed.versionCode,
                                    availableVersionLabel = cachedTag,
                                    availableVersionCode = null,
                                    releaseNotes = gitApp.latestReleaseNotes,
                                    detectedAt = nowEpochMillis,
                                )
                            } else if (eval is GitCachedUpdateEvaluation.SignatureMismatch) {
                                sourceIssues.add("${gitApp.displayName}: installed app signature does not match pinned signer")
                            }
                        }
                    }
                    is GitReleaseCheckResult.Releases -> {
                        if (gitApp.provider == GitProvider.GITHUB && result.rateLimit != null) {
                            latestGitHubRateLimit = result.rateLimit
                        }
                        when (val eval = GitUpdateEvaluator.evaluateReleases(gitApp, installed, result.releases, supportedAbis)) {
                            is GitUpdateEvaluation.UpdateAvailable -> {
                                gitCacheUpdates.add(
                                    GitCacheUpdate(
                                        appId = gitApp.id,
                                        etag = result.etag,
                                        releaseId = eval.release.id,
                                        releaseTag = eval.release.tagName,
                                        releaseNotes = eval.release.body,
                                    )
                                )
                                gitUpdatesByPkg[pkgName] = AvailableUpdate(
                                    packageName = pkgName,
                                    appName = gitApp.displayName,
                                    sourceId = gitApp.id,
                                    sourceLabel = formatGitSourceLabel(gitApp),
                                    installedVersionName = installed.versionName,
                                    installedVersionCode = installed.versionCode,
                                    availableVersionLabel = eval.release.tagName,
                                    availableVersionCode = null,
                                    releaseNotes = eval.release.body.ifBlank { null },
                                    detectedAt = nowEpochMillis,
                                )
                            }
                            GitUpdateEvaluation.NoCompatibleAsset, GitUpdateEvaluation.SignatureMismatch -> {
                                if (eval is GitUpdateEvaluation.SignatureMismatch) {
                                    sourceIssues.add("${gitApp.displayName}: installed app signature does not match pinned signer")
                                }
                                gitCacheUpdates.add(
                                    GitCacheUpdate(
                                        appId = gitApp.id,
                                        etag = result.etag,
                                        releaseId = null,
                                        releaseTag = null,
                                        releaseNotes = null,
                                        clearCachedRelease = true,
                                    )
                                )
                            }
                            GitUpdateEvaluation.UpToDate -> {
                                val matched = result.releases.firstOrNull {
                                    !it.isDraft && (gitApp.includePrereleases || !it.isPrerelease)
                                }
                                gitCacheUpdates.add(
                                    GitCacheUpdate(
                                        appId = gitApp.id,
                                        etag = result.etag,
                                        releaseId = matched?.id,
                                        releaseTag = matched?.tagName,
                                        releaseNotes = matched?.body,
                                    )
                                )
                            }
                        }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failed += 1
                failedSourceIds.add(gitApp.id)
                sourceIssues.add("${gitApp.displayName}: ${describeSourceError(e)}")
            }
        }

        // 3. Merge unified updates (Git source wins for Git-tracked apps unless pinned to an F-Droid repo).
        val results = LinkedHashMap<String, AvailableUpdate>()
        results.putAll(gitUpdatesByPkg)

        for ((pkgName, installed) in installedByPkg) {
            if (pkgName in results) continue
            val pinnedSource = pinnedSources[pkgName]
            if (pinnedSource != null && pinnedSource !in fdroidIndexes) continue

            val candidateRepos = if (pinnedSource != null) {
                listOfNotNull(fdroidIndexes[pinnedSource])
            } else {
                fdroidIndexes.values.toList()
            }

            var bestUpdate: AvailableUpdate? = null
            for ((repo, index) in candidateRepos) {
                val app = index.apps[pkgName] ?: continue
                val bestVersion = FDroidVersionSelector.selectBestCompatibleVersion(
                    versions = app.versions,
                    deviceSdk = deviceSdk,
                    supportedAbis = supportedAbis,
                    installed = installed,
                ) ?: continue

                if (bestVersion.versionCode > installed.versionCode) {
                    if (bestUpdate == null || bestVersion.versionCode > (bestUpdate.availableVersionCode ?: 0L)) {
                        bestUpdate = AvailableUpdate(
                            packageName = pkgName,
                            appName = app.name,
                            sourceId = repo.id,
                            sourceLabel = repo.name,
                            installedVersionName = installed.versionName,
                            installedVersionCode = installed.versionCode,
                            availableVersionLabel = bestVersion.versionName,
                            availableVersionCode = bestVersion.versionCode,
                            releaseNotes = bestVersion.whatsNew,
                            detectedAt = nowEpochMillis,
                        )
                    }
                }
            }
            if (bestUpdate != null) {
                results[pkgName] = bestUpdate
            }
        }

        // 4. Preserve still-valid cached updates from sources that transiently failed during this run.
        for (existing in existingUpdates) {
            if (existing.sourceId in failedSourceIds &&
                existing.packageName in installedByPkg &&
                existing.packageName !in results
            ) {
                results[existing.packageName] = existing
            }
        }

        return UpdateCheckRunResult(
            availableUpdates = results.values.sortedBy { it.appName.lowercase() },
            fdroidSyncUpdates = fdroidSyncUpdates,
            gitCacheUpdates = gitCacheUpdates,
            failedSourceIds = failedSourceIds,
            latestGitHubRateLimit = latestGitHubRateLimit,
            sourcesAttempted = attempted,
            sourcesFailed = failed,
            sourceIssues = sourceIssues,
        )
    }

    private fun formatGitSourceLabel(app: GitReleaseApp): String =
        "${app.provider.name.lowercase().replaceFirstChar { it.uppercase() }} (${app.owner}/${app.repo})"

    private fun describeSourceError(e: Exception): String = when (e) {
        is GitReleaseException.RateLimited ->
            "API rate limit exceeded — add a GitHub token in Settings or try again later"
        is GitReleaseException.Unauthorized ->
            "Authentication token rejected (HTTP 401)"
        is GitReleaseException.RepositoryNotFound ->
            "Repository not found (HTTP 404)"
        is GitReleaseException.InvalidAssetFilterRegex ->
            "Invalid asset filter regex"
        is FDroidException.FingerprintMismatch ->
            "Repository signing fingerprint mismatch"
        is FDroidException.TimestampRollback ->
            "Repository timestamp rollback rejected"
        is FDroidException.JarVerificationFailed ->
            "Repository signature verification failed"
        is FDroidException.ChecksumMismatch ->
            "Repository index checksum mismatch"
        else -> e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName
    }
}
