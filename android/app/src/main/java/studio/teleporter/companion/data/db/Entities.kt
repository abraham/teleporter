package studio.teleporter.companion.data.db

import androidx.room.Entity
import androidx.room.PrimaryKey
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig

@Entity(tableName = "fdroid_repos")
data class FDroidRepoEntity(
    @PrimaryKey val id: String,
    val name: String,
    val url: String,
    val fingerprintSha256: String,
    val enabled: Boolean = true,
    val priority: Int = 0,
    val lastTimestamp: Long? = null,
    val lastSyncedAt: Long? = null,
) {
    fun toConfig(): FDroidRepoConfig = FDroidRepoConfig(
        id = id,
        name = name,
        url = url,
        fingerprintSha256 = fingerprintSha256,
        enabled = enabled,
        priority = priority,
    )

    companion object {
        fun fromConfig(
            config: FDroidRepoConfig,
            existing: FDroidRepoEntity? = null,
        ): FDroidRepoEntity = FDroidRepoEntity(
            id = config.id,
            name = config.name,
            url = config.url,
            fingerprintSha256 = config.fingerprintSha256.uppercase(),
            enabled = config.enabled,
            priority = config.priority,
            lastTimestamp = existing?.lastTimestamp,
            lastSyncedAt = existing?.lastSyncedAt,
        )
    }
}

@Entity(tableName = "git_release_apps")
data class GitReleaseAppEntity(
    @PrimaryKey val id: String,
    val provider: String,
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
    fun toConfig(): GitReleaseAppConfig = GitReleaseAppConfig(
        id = id,
        provider = when (provider.lowercase()) {
            "gitlab" -> GitProviderKind.GITLAB
            "gitea" -> GitProviderKind.GITEA
            else -> GitProviderKind.GITHUB
        },
        displayName = displayName,
        repoUrl = repoUrl,
        owner = owner,
        repo = repo,
        assetFilterRegex = assetFilterRegex,
        includePrereleases = includePrereleases,
        pinnedPackageName = pinnedPackageName,
        pinnedSignerSha256 = pinnedSignerSha256,
        lastInstalledTag = lastInstalledTag,
        lastInstalledReleaseId = lastInstalledReleaseId,
        lastInstalledVersionCode = lastInstalledVersionCode,
        enabled = enabled,
    )

    companion object {
        fun fromConfig(
            config: GitReleaseAppConfig,
            existing: GitReleaseAppEntity? = null,
        ): GitReleaseAppEntity = GitReleaseAppEntity(
            id = config.id,
            provider = config.provider.name.lowercase(),
            displayName = config.displayName,
            repoUrl = config.repoUrl,
            owner = config.owner,
            repo = config.repo,
            assetFilterRegex = config.assetFilterRegex,
            includePrereleases = config.includePrereleases,
            pinnedPackageName = config.pinnedPackageName,
            pinnedSignerSha256 = config.pinnedSignerSha256?.uppercase(),
            lastInstalledTag = config.lastInstalledTag,
            lastInstalledReleaseId = config.lastInstalledReleaseId,
            lastInstalledVersionCode = config.lastInstalledVersionCode,
            enabled = config.enabled,
            etag = existing?.etag,
            latestReleaseId = existing?.latestReleaseId,
            latestReleaseTag = existing?.latestReleaseTag,
            latestReleaseNotes = existing?.latestReleaseNotes,
            lastCheckedAt = existing?.lastCheckedAt,
        )
    }
}

@Entity(tableName = "available_updates")
data class AvailableUpdateEntity(
    @PrimaryKey val packageName: String,
    val appName: String,
    val sourceId: String,
    val sourceLabel: String,
    val installedVersionName: String,
    val installedVersionCode: Long,
    val availableVersionLabel: String,
    val availableVersionCode: Long? = null,
    val releaseNotes: String? = null,
    val detectedAt: Long,
)

@Entity(tableName = "ignored_packages")
data class IgnoredPackageEntity(
    @PrimaryKey val packageName: String,
)

@Entity(tableName = "pinned_package_sources")
data class PinnedSourceEntity(
    @PrimaryKey val packageName: String,
    val sourceId: String,
)
