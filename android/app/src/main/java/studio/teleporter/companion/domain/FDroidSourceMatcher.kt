package studio.teleporter.companion.domain

import kotlinx.serialization.json.JsonObject
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.fdroid.FDroidStreamingParsers
import studio.teleporter.companion.data.scanner.InstalledAppInfo

/**
 * Pure matcher that maps installed packages to enabled F-Droid repository display names using
 * cached F-Droid index snapshots (requiring compatible signing keys when known) and pending
 * v1-fallback updates.
 */
object FDroidSourceMatcher {
    fun resolveMatchedRepos(
        fdroidRepos: List<FDroidRepoEntity>,
        installedApps: List<InstalledAppInfo>,
        availableUpdates: List<AvailableUpdateEntity> = emptyList(),
        readSnapshotJson: (repoId: String) -> JsonObject?,
    ): Map<String, String> {
        val enabledRepos = fdroidRepos.filter { it.enabled }.sortedBy { it.priority }
        val enabledById = enabledRepos.associateBy { it.id }
        val installedByPkg = installedApps.associateBy { it.packageName }
        val matched = LinkedHashMap<String, String>()

        for (repo in enabledRepos) {
            val cachedJson = readSnapshotJson(repo.id) ?: continue
            val index = runCatching {
                FDroidStreamingParsers.decodeV2FromJsonObject(cachedJson)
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
}
