package studio.teleporter.companion.data.db

import androidx.room.Entity
import androidx.room.PrimaryKey
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp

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
    fun toDomain(): FDroidRepo = FDroidRepo(
        id = id,
        name = name,
        url = url,
        fingerprintSha256 = fingerprintSha256,
        enabled = enabled,
        priority = priority,
        lastTimestamp = lastTimestamp,
        lastSyncedAt = lastSyncedAt,
    )

    companion object {
        fun fromDomain(repo: FDroidRepo): FDroidRepoEntity = FDroidRepoEntity(
            id = repo.id,
            name = repo.name,
            url = repo.url,
            fingerprintSha256 = repo.fingerprintSha256.uppercase(),
            enabled = repo.enabled,
            priority = repo.priority,
            lastTimestamp = repo.lastTimestamp,
            lastSyncedAt = repo.lastSyncedAt,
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
    fun toDomain(): GitReleaseApp = GitReleaseApp(
        id = id,
        provider = when (provider.lowercase()) {
            "gitlab" -> GitProvider.GITLAB
            "gitea" -> GitProvider.GITEA
            else -> GitProvider.GITHUB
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
        etag = etag,
        latestReleaseId = latestReleaseId,
        latestReleaseTag = latestReleaseTag,
        latestReleaseNotes = latestReleaseNotes,
        lastCheckedAt = lastCheckedAt,
    )

    companion object {
        fun fromDomain(app: GitReleaseApp): GitReleaseAppEntity = GitReleaseAppEntity(
            id = app.id,
            provider = app.provider.name.lowercase(),
            displayName = app.displayName,
            repoUrl = app.repoUrl,
            owner = app.owner,
            repo = app.repo,
            assetFilterRegex = app.assetFilterRegex,
            includePrereleases = app.includePrereleases,
            pinnedPackageName = app.pinnedPackageName,
            pinnedSignerSha256 = app.pinnedSignerSha256?.uppercase(),
            lastInstalledTag = app.lastInstalledTag,
            lastInstalledReleaseId = app.lastInstalledReleaseId,
            lastInstalledVersionCode = app.lastInstalledVersionCode,
            enabled = app.enabled,
            etag = app.etag,
            latestReleaseId = app.latestReleaseId,
            latestReleaseTag = app.latestReleaseTag,
            latestReleaseNotes = app.latestReleaseNotes,
            lastCheckedAt = app.lastCheckedAt,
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
) {
    fun toDomain(): AvailableUpdate = AvailableUpdate(
        packageName = packageName,
        appName = appName,
        sourceId = sourceId,
        sourceLabel = sourceLabel,
        installedVersionName = installedVersionName,
        installedVersionCode = installedVersionCode,
        availableVersionLabel = availableVersionLabel,
        availableVersionCode = availableVersionCode,
        releaseNotes = releaseNotes,
        detectedAt = detectedAt,
    )

    companion object {
        fun fromDomain(update: AvailableUpdate): AvailableUpdateEntity = AvailableUpdateEntity(
            packageName = update.packageName,
            appName = update.appName,
            sourceId = update.sourceId,
            sourceLabel = update.sourceLabel,
            installedVersionName = update.installedVersionName,
            installedVersionCode = update.installedVersionCode,
            availableVersionLabel = update.availableVersionLabel,
            availableVersionCode = update.availableVersionCode,
            releaseNotes = update.releaseNotes,
            detectedAt = update.detectedAt,
        )
    }
}

@Entity(tableName = "ignored_packages")
data class IgnoredPackageEntity(
    @PrimaryKey val packageName: String,
)

@Entity(tableName = "pinned_package_sources")
data class PinnedSourceEntity(
    @PrimaryKey val packageName: String,
    val sourceId: String,
)
