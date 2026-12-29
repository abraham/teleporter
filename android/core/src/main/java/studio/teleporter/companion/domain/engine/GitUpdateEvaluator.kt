package studio.teleporter.companion.domain.engine

import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.gitreleases.ApkAssetMatcher
import studio.teleporter.companion.gitreleases.GitReleaseInfo
import studio.teleporter.companion.gitreleases.GitUpdateEvaluation
import studio.teleporter.companion.gitreleases.VersionComparator

sealed class GitCachedUpdateEvaluation {
    data object UpdateAvailable : GitCachedUpdateEvaluation()
    data object UpToDate : GitCachedUpdateEvaluation()
    data object SignatureMismatch : GitCachedUpdateEvaluation()
}

/**
 * Pure update evaluation logic for tracked Git releases, separating signer/version comparison
 * from APK asset selection so HTTP 304 cached releases can be re-evaluated without fabricating
 * synthetic assets.
 */
object GitUpdateEvaluator {
    fun evaluateVersionAndSigner(
        app: GitReleaseApp,
        installed: InstalledApp,
        candidateReleaseId: String,
        candidateTagName: String,
    ): GitCachedUpdateEvaluation {
        val pinnedSigner = app.pinnedSignerSha256
        if (pinnedSigner != null && installed.signerSha256s.isNotEmpty() && !installed.matchesSigner(pinnedSigner)) {
            return GitCachedUpdateEvaluation.SignatureMismatch
        }

        val lastInstallApplies = app.lastInstallAppliesTo(installed)
        val lastInstalledTag = app.lastInstalledTag.takeIf { lastInstallApplies }
        if (lastInstallApplies && app.lastInstalledReleaseId != null && app.lastInstalledReleaseId == candidateReleaseId) {
            return GitCachedUpdateEvaluation.UpToDate
        }
        if (lastInstalledTag != null &&
            VersionComparator.normalizeTag(lastInstalledTag) == VersionComparator.normalizeTag(candidateTagName)
        ) {
            return GitCachedUpdateEvaluation.UpToDate
        }

        val candidateSemVer = VersionComparator.parse(candidateTagName)
        if (candidateSemVer != null) {
            val installedSemVer = VersionComparator.parse(installed.versionName)
            if (installedSemVer != null && candidateSemVer <= installedSemVer) {
                return GitCachedUpdateEvaluation.UpToDate
            }
            val lastTagSemVer = lastInstalledTag?.let { VersionComparator.parse(it) }
            if (lastTagSemVer != null && candidateSemVer <= lastTagSemVer) {
                return GitCachedUpdateEvaluation.UpToDate
            }
        }

        return GitCachedUpdateEvaluation.UpdateAvailable
    }

    fun evaluateReleases(
        app: GitReleaseApp,
        installed: InstalledApp,
        releases: List<GitReleaseInfo>,
        supportedAbis: List<String>,
    ): GitUpdateEvaluation {
        val chosen = releases.firstNotNullOfOrNull { rel ->
            if (rel.isDraft || (!app.includePrereleases && rel.isPrerelease)) return@firstNotNullOfOrNull null
            val asset = ApkAssetMatcher.selectBest(rel.assets, supportedAbis, app.assetFilterRegex)
                ?: return@firstNotNullOfOrNull null
            rel to asset
        } ?: return GitUpdateEvaluation.NoCompatibleAsset

        val (release, asset) = chosen
        return when (evaluateVersionAndSigner(app, installed, release.id, release.tagName)) {
            GitCachedUpdateEvaluation.SignatureMismatch -> GitUpdateEvaluation.SignatureMismatch
            GitCachedUpdateEvaluation.UpToDate -> GitUpdateEvaluation.UpToDate
            GitCachedUpdateEvaluation.UpdateAvailable ->
                GitUpdateEvaluation.UpdateAvailable(release = release, matchedAsset = asset)
        }
    }
}
