package studio.teleporter.companion.sync

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp

/**
 * Shared configuration synced over USB ADB between Teleporter Studio and Teleporter Companion.
 * Matches `shared/protocol/sync-config.schema.json`.
 */
@Serializable
data class SyncConfig(
    val schemaVersion: Int = 1,
    val updatedAt: String,
    val fdroidRepos: List<FDroidRepoConfig> = emptyList(),
    val gitReleaseApps: List<GitReleaseAppConfig> = emptyList(),
    val ignoredPackages: List<String> = emptyList(),
    val pinnedPackageSources: Map<String, String> = emptyMap(),
)

@Serializable
data class FDroidRepoConfig(
    val id: String,
    val name: String,
    val url: String,
    val fingerprintSha256: String,
    val enabled: Boolean = true,
    val priority: Int = 0,
) {
    fun toDomain(existing: FDroidRepo? = null): FDroidRepo = FDroidRepo(
        id = id,
        name = name,
        url = url,
        fingerprintSha256 = fingerprintSha256.uppercase(),
        enabled = enabled,
        priority = priority,
        lastTimestamp = existing?.lastTimestamp,
        lastSyncedAt = existing?.lastSyncedAt,
    )

    companion object {
        fun fromDomain(repo: FDroidRepo): FDroidRepoConfig = FDroidRepoConfig(
            id = repo.id,
            name = repo.name,
            url = repo.url,
            fingerprintSha256 = repo.fingerprintSha256,
            enabled = repo.enabled,
            priority = repo.priority,
        )
    }
}

@Serializable
enum class GitProviderKind {
    @SerialName("github")
    GITHUB,

    @SerialName("gitlab")
    GITLAB,

    @SerialName("gitea")
    GITEA;

    fun toDomain(): GitProvider = when (this) {
        GITHUB -> GitProvider.GITHUB
        GITLAB -> GitProvider.GITLAB
        GITEA -> GitProvider.GITEA
    }

    companion object {
        fun fromDomain(provider: GitProvider): GitProviderKind = when (provider) {
            GitProvider.GITHUB -> GITHUB
            GitProvider.GITLAB -> GITLAB
            GitProvider.GITEA -> GITEA
        }
    }
}

@Serializable
data class GitReleaseAppConfig(
    val id: String,
    val provider: GitProviderKind,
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
) {
    fun toDomain(existing: GitReleaseApp? = null): GitReleaseApp = GitReleaseApp(
        id = id,
        provider = provider.toDomain(),
        displayName = displayName,
        repoUrl = repoUrl,
        owner = owner,
        repo = repo,
        assetFilterRegex = assetFilterRegex,
        includePrereleases = includePrereleases,
        pinnedPackageName = pinnedPackageName,
        pinnedSignerSha256 = pinnedSignerSha256?.uppercase(),
        lastInstalledTag = lastInstalledTag,
        lastInstalledReleaseId = lastInstalledReleaseId,
        lastInstalledVersionCode = lastInstalledVersionCode,
        enabled = enabled,
        etag = existing?.etag,
        latestReleaseId = existing?.latestReleaseId,
        latestReleaseTag = existing?.latestReleaseTag,
        latestReleaseNotes = existing?.latestReleaseNotes,
        lastCheckedAt = existing?.lastCheckedAt,
    )

    companion object {
        fun fromDomain(app: GitReleaseApp): GitReleaseAppConfig = GitReleaseAppConfig(
            id = app.id,
            provider = GitProviderKind.fromDomain(app.provider),
            displayName = app.displayName,
            repoUrl = app.repoUrl,
            owner = app.owner,
            repo = app.repo,
            assetFilterRegex = app.assetFilterRegex,
            includePrereleases = app.includePrereleases,
            pinnedPackageName = app.pinnedPackageName,
            pinnedSignerSha256 = app.pinnedSignerSha256,
            lastInstalledTag = app.lastInstalledTag,
            lastInstalledReleaseId = app.lastInstalledReleaseId,
            lastInstalledVersionCode = app.lastInstalledVersionCode,
            enabled = app.enabled,
        )
    }
}

@Serializable
data class InstalledPackageDto(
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
    fun toDomain(): InstalledApp = InstalledApp(
        packageName = packageName,
        appName = appName,
        versionCode = versionCode,
        versionName = versionName,
        installerPackageName = installerPackageName,
        initiatingPackageName = initiatingPackageName,
        signerSha256s = signerSha256s,
        pastSignerSha256s = pastSignerSha256s,
        isSystemApp = isSystemApp,
        isUpdatedSystemApp = isUpdatedSystemApp,
        isDisabled = isDisabled,
    )

    companion object {
        fun fromDomain(app: InstalledApp): InstalledPackageDto = InstalledPackageDto(
            packageName = app.packageName,
            appName = app.appName,
            versionCode = app.versionCode,
            versionName = app.versionName,
            installerPackageName = app.installerPackageName,
            initiatingPackageName = app.initiatingPackageName,
            signerSha256s = app.signerSha256s,
            pastSignerSha256s = app.pastSignerSha256s,
            isSystemApp = app.isSystemApp,
            isUpdatedSystemApp = app.isUpdatedSystemApp,
            isDisabled = app.isDisabled,
        )
    }
}
