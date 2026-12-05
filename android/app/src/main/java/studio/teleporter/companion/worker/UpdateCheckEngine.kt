package studio.teleporter.companion.worker

import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.fdroid.FDroidCheckState
import studio.teleporter.companion.data.fdroid.FDroidException
import studio.teleporter.companion.data.fdroid.FDroidFilteredIndex
import studio.teleporter.companion.data.fdroid.FDroidPackageVersion
import studio.teleporter.companion.data.fdroid.FDroidRepoChecker
import studio.teleporter.companion.data.fdroid.FDroidSyncOutcome
import studio.teleporter.companion.data.gitreleases.GitRateLimitInfo
import studio.teleporter.companion.data.gitreleases.GitReleaseCheckResult
import studio.teleporter.companion.data.gitreleases.GitReleaseChecker
import studio.teleporter.companion.data.gitreleases.GitReleaseException
import studio.teleporter.companion.data.gitreleases.GitUpdateEvaluation
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.sync.GitProviderKind

@Serializable
private data class CachedFDroidSnapshot(
    val timestamp: Long,
    val coveredPackages: Set<String>,
    val filteredIndexV2Json: JsonObject? = null,
)

class FDroidSnapshotCache(private val cacheDir: File) {
    private val json = Json { ignoreUnknownKeys = true }

    fun read(repoId: String): FDroidCheckState? {
        val file = fileFor(repoId)
        if (!file.isFile) return null
        return runCatching {
            val snap = json.decodeFromString(CachedFDroidSnapshot.serializer(), file.readText())
            FDroidCheckState(
                timestamp = snap.timestamp,
                filteredIndexV2Json = snap.filteredIndexV2Json,
                coveredPackages = snap.coveredPackages,
            )
        }.getOrNull()
    }

    fun write(repoId: String, state: FDroidCheckState) {
        cacheDir.mkdirs()
        val snap = CachedFDroidSnapshot(
            timestamp = state.timestamp,
            coveredPackages = state.coveredPackages,
            filteredIndexV2Json = state.filteredIndexV2Json,
        )
        fileFor(repoId).writeText(json.encodeToString(snap))
    }

    /**
     * Resolves enabled F-Droid repository display names for installed packages matched in cached
     * F-Droid index snapshots (requiring a matching signing key when known) or pending updates.
     */
    fun resolveMatchedRepos(
        fdroidRepos: List<FDroidRepoEntity>,
        installedApps: List<InstalledAppInfo>,
        availableUpdates: List<AvailableUpdateEntity> = emptyList(),
    ): Map<String, String> {
        val enabledRepos = fdroidRepos.filter { it.enabled }.sortedBy { it.priority }
        val enabledById = enabledRepos.associateBy { it.id }
        val installedByPkg = installedApps.associateBy { it.packageName }
        val matched = LinkedHashMap<String, String>()

        for (repo in enabledRepos) {
            val cachedJson = read(repo.id)?.filteredIndexV2Json ?: continue
            val index = runCatching {
                studio.teleporter.companion.data.fdroid.FDroidStreamingParsers.decodeV2FromJsonObject(cachedJson)
            }.getOrNull() ?: continue

            for ((pkgName, app) in index.apps) {
                if (pkgName in matched) continue
                val installed = installedByPkg[pkgName] ?: continue
                val repoSigners = app.versions.flatMap { it.signerSha256s }.distinct()
                val signerCompatible = installed.signerSha256s.isEmpty() ||
                    repoSigners.isEmpty() ||
                    repoSigners.any { installed.matchesSigner(it) }
                if (signerCompatible) {
                    matched[pkgName] = repo.name
                }
            }
        }

        // Also include v1-fallback F-Droid matches already present in availableUpdates.
        for (update in availableUpdates) {
            if (update.packageName !in matched && update.sourceId in enabledById) {
                matched[update.packageName] = enabledById.getValue(update.sourceId).name
            }
        }

        return matched
    }

    private fun fileFor(repoId: String): File {
        val safe = repoId.replace(Regex("[^A-Za-z0-9._-]"), "_")
        return File(cacheDir, "$safe.snapshot.json")
    }
}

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
    val availableUpdates: List<AvailableUpdateEntity>,
    val fdroidSyncUpdates: List<FDroidSyncUpdate>,
    val gitCacheUpdates: List<GitCacheUpdate>,
    val failedSourceIds: Set<String> = emptySet(),
    val latestGitHubRateLimit: GitRateLimitInfo? = null,
    val sourcesAttempted: Int,
    val sourcesFailed: Int,
    val sourceIssues: List<String> = emptyList(),
)

/**
 * Pure orchestration engine executed by `UpdateCheckWorker` to compare installed packages against
 * synced F-Droid repos and tracked GitHub/GitLab/Gitea repos without downloading APKs.
 */
class UpdateCheckEngine(
    private val fdroidChecker: FDroidRepoChecker,
    private val gitChecker: GitReleaseChecker,
    private val snapshotCache: FDroidSnapshotCache? = null,
) {
    suspend fun runCheck(
        installedApps: List<InstalledAppInfo>,
        deviceSdk: Int,
        supportedAbis: List<String>,
        fdroidRepos: List<FDroidRepoEntity>,
        gitApps: List<GitReleaseAppEntity>,
        ignoredPackages: Set<String>,
        pinnedSources: Map<String, String>,
        existingUpdates: List<AvailableUpdateEntity> = emptyList(),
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
        val fdroidIndexes = LinkedHashMap<String, Pair<FDroidRepoEntity, FDroidFilteredIndex>>()
        val fdroidSyncUpdates = mutableListOf<FDroidSyncUpdate>()

        for (repo in enabledFDroidRepos) {
            attempted += 1
            val prev = snapshotCache?.read(repo.id)
                ?: repo.lastTimestamp?.let { FDroidCheckState(timestamp = it) }
            try {
                when (val outcome = fdroidChecker.check(repo.toConfig(), installedPkgNames, prev)) {
                    is FDroidSyncOutcome.NotModified -> {
                        val cachedJson = prev?.filteredIndexV2Json
                        if (cachedJson != null) {
                            val decoded = studio.teleporter.companion.data.fdroid.FDroidStreamingParsers.decodeV2FromJsonObject(cachedJson)
                            fdroidIndexes[repo.id] = repo to decoded
                        }
                    }
                    is FDroidSyncOutcome.Updated -> {
                        fdroidIndexes[repo.id] = repo to outcome.index
                        fdroidSyncUpdates.add(FDroidSyncUpdate(repo.id, outcome.index.timestamp))
                        snapshotCache?.write(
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
        val gitUpdatesByPkg = LinkedHashMap<String, AvailableUpdateEntity>()
        val gitCacheUpdates = mutableListOf<GitCacheUpdate>()

        for (gitEntity in enabledGitApps) {
            val pkgName = gitEntity.pinnedPackageName ?: continue
            val pinnedSource = pinnedSources[pkgName]
            if (pinnedSource != null && pinnedSource != gitEntity.id) continue
            val installed = installedByPkg[pkgName] ?: continue

            attempted += 1
            try {
                val config = gitEntity.toConfig()
                when (val result = gitChecker.fetchReleases(config, etag = gitEntity.etag)) {
                    is GitReleaseCheckResult.NotModified -> {
                        if (config.provider == GitProviderKind.GITHUB && result.rateLimit != null) {
                            latestGitHubRateLimit = result.rateLimit
                        }
                        gitCacheUpdates.add(GitCacheUpdate(gitEntity.id, result.etag, null, null, null))
                        // Only cached releases that previously matched a compatible APK are persisted here.
                        val cachedTag = gitEntity.latestReleaseTag
                        val cachedId = gitEntity.latestReleaseId
                        if (cachedTag != null && cachedId != null) {
                            val syntheticRelease = studio.teleporter.companion.data.gitreleases.GitReleaseInfo(
                                id = cachedId,
                                tagName = cachedTag,
                                name = cachedTag,
                                body = gitEntity.latestReleaseNotes.orEmpty(),
                                isDraft = false,
                                isPrerelease = false,
                                assets = listOf(
                                    studio.teleporter.companion.data.gitreleases.GitReleaseAssetInfo(
                                        name = "cached-universal.apk",
                                        downloadUrl = config.repoUrl,
                                    )
                                ),
                            )
                            val eval = GitReleaseChecker.evaluateUpdate(config.copy(assetFilterRegex = null), installed, listOf(syntheticRelease), supportedAbis)
                            if (eval is GitUpdateEvaluation.UpdateAvailable) {
                                gitUpdatesByPkg[pkgName] = AvailableUpdateEntity(
                                    packageName = pkgName,
                                    appName = config.displayName,
                                    sourceId = config.id,
                                    sourceLabel = "${config.provider.name.lowercase().replaceFirstChar { it.uppercase() }} (${config.owner}/${config.repo})",
                                    installedVersionName = installed.versionName,
                                    installedVersionCode = installed.versionCode,
                                    availableVersionLabel = cachedTag,
                                    availableVersionCode = null,
                                    releaseNotes = gitEntity.latestReleaseNotes,
                                    detectedAt = nowEpochMillis,
                                )
                            }
                        }
                    }
                    is GitReleaseCheckResult.Releases -> {
                        if (config.provider == GitProviderKind.GITHUB && result.rateLimit != null) {
                            latestGitHubRateLimit = result.rateLimit
                        }
                        val eval = GitReleaseChecker.evaluateUpdate(config, installed, result.releases, supportedAbis)
                        when (eval) {
                            is GitUpdateEvaluation.UpdateAvailable -> {
                                gitCacheUpdates.add(
                                    GitCacheUpdate(
                                        appId = gitEntity.id,
                                        etag = result.etag,
                                        releaseId = eval.release.id,
                                        releaseTag = eval.release.tagName,
                                        releaseNotes = eval.release.body,
                                    )
                                )
                                gitUpdatesByPkg[pkgName] = AvailableUpdateEntity(
                                    packageName = pkgName,
                                    appName = config.displayName,
                                    sourceId = config.id,
                                    sourceLabel = "${config.provider.name.lowercase().replaceFirstChar { it.uppercase() }} (${config.owner}/${config.repo})",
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
                                    sourceIssues.add("${config.displayName}: installed app signature does not match pinned signer")
                                }
                                // Clear cached release so subsequent 304 NotModified never emits a false update.
                                gitCacheUpdates.add(
                                    GitCacheUpdate(
                                        appId = gitEntity.id,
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
                                    !it.isDraft && (config.includePrereleases || !it.isPrerelease)
                                }
                                gitCacheUpdates.add(
                                    GitCacheUpdate(
                                        appId = gitEntity.id,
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
                failedSourceIds.add(gitEntity.id)
                sourceIssues.add("${gitEntity.displayName}: ${describeSourceError(e)}")
            }
        }

        // 3. Merge unified updates (Git source wins for Git-tracked apps unless pinned to an F-Droid repo).
        val results = LinkedHashMap<String, AvailableUpdateEntity>()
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

            var bestUpdate: AvailableUpdateEntity? = null
            for ((repoEntity, index) in candidateRepos) {
                val app = index.apps[pkgName] ?: continue
                val bestVersion = selectBestCompatibleFDroidVersion(
                    versions = app.versions,
                    deviceSdk = deviceSdk,
                    supportedAbis = supportedAbis,
                    installed = installed,
                ) ?: continue

                if (bestVersion.versionCode > installed.versionCode) {
                    if (bestUpdate == null || bestVersion.versionCode > (bestUpdate.availableVersionCode ?: 0L)) {
                        bestUpdate = AvailableUpdateEntity(
                            packageName = pkgName,
                            appName = app.name,
                            sourceId = repoEntity.id,
                            sourceLabel = repoEntity.name,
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

    private fun selectBestCompatibleFDroidVersion(
        versions: List<FDroidPackageVersion>,
        deviceSdk: Int,
        supportedAbis: List<String>,
        installed: InstalledAppInfo,
    ): FDroidPackageVersion? {
        val abiPriority = supportedAbis.mapIndexed { idx, abi -> abi.lowercase() to idx }.toMap()

        return versions
            .mapNotNull { v ->
                if (v.minSdkVersion != null && v.minSdkVersion > deviceSdk) return@mapNotNull null
                if (v.maxSdkVersion != null && v.maxSdkVersion < deviceSdk) return@mapNotNull null

                val abiRank = if (v.nativeCode.isEmpty()) {
                    Int.MAX_VALUE
                } else {
                    v.nativeCode.mapNotNull { abiPriority[it.lowercase()] }.minOrNull()
                        ?: return@mapNotNull null // Strictly exclude incompatible ABIs (e.g. 32-bit on 64-bit-only)
                }

                if (installed.signerSha256s.isNotEmpty() && v.signerSha256s.isNotEmpty()) {
                    if (v.signerSha256s.none { installed.matchesSigner(it) }) return@mapNotNull null
                }

                v to abiRank
            }
            .sortedWith(
                compareByDescending<Pair<FDroidPackageVersion, Int>> { it.first.versionCode }
                    .thenBy { it.second }
                    .thenBy { it.first.sha256 }
            )
            .firstOrNull()
            ?.first
    }
}
