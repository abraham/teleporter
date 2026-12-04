package studio.teleporter.companion.sync

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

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
)

@Serializable
enum class GitProviderKind {
    @SerialName("github")
    GITHUB,

    @SerialName("gitlab")
    GITLAB,

    @SerialName("gitea")
    GITEA,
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
)
