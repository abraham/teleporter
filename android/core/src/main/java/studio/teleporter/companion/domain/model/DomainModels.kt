package studio.teleporter.companion.domain.model

import studio.teleporter.companion.domain.crypto.SigningCertExtractor

enum class GitProvider {
    GITHUB,
    GITLAB,
    GITEA,
}

data class FDroidRepo(
    val id: String,
    val name: String,
    val url: String,
    val fingerprintSha256: String,
    val enabled: Boolean = true,
    val priority: Int = 0,
    val lastTimestamp: Long? = null,
    val lastSyncedAt: Long? = null,
) {
    companion object {
        val OFFICIAL_FDROID_REPO = FDroidRepo(
            id = "fdroid-official",
            name = "F-Droid",
            url = "https://f-droid.org/repo",
            fingerprintSha256 = "43238D512C1E5EB2D6569F4A3AFBF5523418B82E0A3ED1552770ABB9A9C9CCAB",
            enabled = true,
            priority = 0,
        )
    }
}

data class GitReleaseApp(
    val id: String,
    val provider: GitProvider,
    val displayName: String,
    val repoUrl: String,
    val owner: String,
    val repo: String,
    val assetFilterRegex: String? = null,
    val includePrereleases: Boolean = false,
    val pinnedPackageName: String? = null,
    val pinnedSignerSha256: String? = null,
    val lastInstalledTag: String? = null,
    val lastInstalledReleaseId: String? = null,
    val lastInstalledVersionCode: Int? = null,
    val enabled: Boolean = true,
    val etag: String? = null,
    val latestReleaseId: String? = null,
    val latestReleaseTag: String? = null,
    val latestReleaseNotes: String? = null,
    val lastCheckedAt: Long? = null,
) {
    /**
     * Whether the `lastInstalled…` fields can describe this phone's copy of the app. They are shared by every phone
     * that syncs, so they may record an install made on another one.
     */
    fun lastInstallAppliesTo(installed: InstalledApp): Boolean =
        lastInstalledVersionCode == null || installed.versionCode >= lastInstalledVersionCode
}

data class AvailableUpdate(
    val packageName: String,
    val appName: String,
    val sourceId: String,
    val sourceLabel: String,
    val installedVersionName: String,
    val installedVersionCode: Long,
    val availableVersionLabel: String,
    val availableVersionCode: Long? = null,
    val releaseNotes: String? = null,
    val detectedAt: Long,
) {
    val displayInstalledVersion: String get() = displayVersion(installedVersionName)
    val displayAvailableVersion: String get() = displayVersion(availableVersionLabel)

    /** "installed → available" for display; drops a leading "v" so APK names and release tags match. */
    val versionChangeLabel: String get() = "$displayInstalledVersion → $displayAvailableVersion"

    private companion object {
        fun displayVersion(raw: String): String {
            val t = raw.trim()
            return if (t.length > 1 && (t[0] == 'v' || t[0] == 'V') && t[1].isDigit()) t.substring(1) else t
        }
    }
}

data class InstalledApp(
    val packageName: String,
    val appName: String,
    val versionCode: Long,
    val versionName: String,
    val installerPackageName: String? = null,
    val initiatingPackageName: String? = null,
    val signerSha256s: List<String> = emptyList(),
    val pastSignerSha256s: List<String> = emptyList(),
    val isSystemApp: Boolean = false,
    val isUpdatedSystemApp: Boolean = false,
    val isDisabled: Boolean = false,
) {
    val isADBSideloaded: Boolean
        get() = initiatingPackageName == SHELL_PACKAGE

    fun matchesSigner(expectedSha256: String): Boolean {
        val normalized = SigningCertExtractor.normalizeFingerprint(expectedSha256)
        if (normalized.isEmpty()) return false
        return signerSha256s.any { it.equals(normalized, ignoreCase = true) } ||
            pastSignerSha256s.any { it.equals(normalized, ignoreCase = true) }
    }

    companion object {
        const val SHELL_PACKAGE = "com.android.shell"
    }
}

data class NotificationHistory(
    val lastNotifiedDigest: String? = null,
    val lastNotifiedEpochMillis: Long? = null,
)

interface TokenStore {
    fun readToken(account: String): String?
    fun saveToken(account: String, token: String)
    fun deleteToken(account: String)

    companion object {
        const val ACCOUNT_GITHUB = "github"
        const val ACCOUNT_GITLAB = "gitlab"
        const val ACCOUNT_GITEA = "gitea"
    }
}
