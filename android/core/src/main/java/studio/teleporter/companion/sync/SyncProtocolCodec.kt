package studio.teleporter.companion.sync

import java.net.URI
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.time.Instant
import java.util.Base64
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import studio.teleporter.companion.domain.model.InstalledApp

object SyncCallerAccess {
    const val SHELL_UID = 2000

    fun isAllowed(callingUid: Int, myUid: Int): Boolean =
        callingUid == SHELL_UID || callingUid == myUid
}

object SyncProtocolCodec {
    const val AUTHORITY = "studio.teleporter.companion.sync"
    const val PROTOCOL_VERSION = 1
    const val SOCKET_NAME = "teleporter_sync"
    const val SOCKET_NAME_PREFIX = "teleporter_sync_"
    const val BINDER_FALLBACK_THRESHOLD_BYTES = 256 * 1024
    const val MAX_SOCKET_FRAME_BYTES = 32 * 1024 * 1024

    const val METHOD_PING = "ping"
    const val METHOD_PULL_CONFIG = "pullConfig"
    const val METHOD_PUSH_CONFIG = "pushConfig"
    const val METHOD_GET_INSTALLED_PACKAGES = "getInstalledPackages"
    const val METHOD_START_SOCKET_SERVER = "startSocketServer"

    const val EXTRA_EXPECTED_REVISION = "expectedRevision"
    const val ERROR_CONFIG_CHANGED = "configChanged"

    private val PACKAGE_NAME_REGEX = Regex("^[a-zA-Z][a-zA-Z0-9_]*(\\.[a-zA-Z][a-zA-Z0-9_]*)+$")
    private val SHA256_HEX_REGEX = Regex("^[0-9A-Fa-f]{64}$")
    private val REPO_SLUG_REGEX = Regex("^[A-Za-z0-9._-]+$")
    private val SOCKET_NAME_REGEX = Regex("^teleporter_sync_[0-9a-f]{16,64}$")

    // Strict JSON parser for SyncConfig enforces `additionalProperties: false` from sync-config.schema.json.
    private val strictConfigJson = Json {
        ignoreUnknownKeys = false
        encodeDefaults = true
    }

    private val packagesJson = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    fun exceedsBinderThreshold(byteLength: Int): Boolean =
        byteLength > BINDER_FALLBACK_THRESHOLD_BYTES

    fun isValidSocketName(socketName: String): Boolean =
        SOCKET_NAME_REGEX.matches(socketName)

    fun isValidRepoSlug(segment: String): Boolean =
        segment.isNotEmpty() &&
            segment.length <= 128 &&
            segment != "." &&
            segment != ".." &&
            REPO_SLUG_REGEX.matches(segment)

    fun encodeBase64Url(text: String): String =
        Base64.getUrlEncoder()
            .withoutPadding()
            .encodeToString(text.toByteArray(StandardCharsets.UTF_8))

    fun decodeBase64Url(encoded: String): String =
        String(Base64.getUrlDecoder().decode(encoded.trim()), StandardCharsets.UTF_8)

    fun encodeConfig(config: SyncConfig): String =
        encodeBase64Url(strictConfigJson.encodeToString(SyncConfig.serializer(), config))

    /**
     * Identifies the content of [config], ignoring `updatedAt` and collection order. Opaque to Teleporter Studio,
     * which echoes it back in `pushConfig` so a push based on outdated settings can be rejected.
     */
    fun configRevision(config: SyncConfig): String {
        val canonical = config.copy(
            updatedAt = "",
            fdroidRepos = config.fdroidRepos.sortedBy { it.id },
            gitReleaseApps = config.gitReleaseApps.sortedBy { it.id },
            ignoredPackages = config.ignoredPackages.sorted(),
            pinnedPackageSources = config.pinnedPackageSources.toSortedMap(),
        )
        val json = strictConfigJson.encodeToString(SyncConfig.serializer(), canonical)
        return MessageDigest.getInstance("SHA-256")
            .digest(json.toByteArray(StandardCharsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
    }

    fun decodeConfig(base64Url: String): SyncConfig {
        val rawJson = decodeBase64Url(base64Url)
        val parsed = strictConfigJson.decodeFromString(SyncConfig.serializer(), rawJson)
        validateConfig(parsed)
        return parsed
    }

    fun validateConfig(config: SyncConfig) {
        require(config.schemaVersion == 1) { "Unsupported schemaVersion: ${config.schemaVersion}" }
        runCatching { Instant.parse(config.updatedAt) }
            .getOrElse { throw IllegalArgumentException("Invalid updatedAt timestamp: ${config.updatedAt}") }

        val seenFDroidIds = HashSet<String>(config.fdroidRepos.size)
        for (repo in config.fdroidRepos) {
            require(repo.id.isNotBlank() && repo.id.length <= 128) { "Invalid fdroidRepos id: ${repo.id}" }
            require(seenFDroidIds.add(repo.id)) { "Duplicate fdroidRepos id: ${repo.id}" }
            require(repo.name.isNotBlank() && repo.name.length <= 128) { "Invalid fdroidRepos name for ${repo.id}" }
            requireHttpsUrl(repo.url, "fdroidRepos.url")
            require(SHA256_HEX_REGEX.matches(repo.fingerprintSha256)) {
                "Invalid fdroidRepos fingerprintSha256 for ${repo.id}"
            }
            require(repo.priority >= 0) { "Negative fdroidRepos priority for ${repo.id}" }
        }

        val seenGitIds = HashSet<String>(config.gitReleaseApps.size)
        for (app in config.gitReleaseApps) {
            require(app.id.isNotBlank() && app.id.length <= 128) { "Invalid gitReleaseApps id: ${app.id}" }
            require(seenGitIds.add(app.id)) { "Duplicate gitReleaseApps id: ${app.id}" }
            require(app.displayName.isNotBlank() && app.displayName.length <= 128) {
                "Invalid gitReleaseApps displayName for ${app.id}"
            }
            val uri = requireHttpsUrl(app.repoUrl, "gitReleaseApps.repoUrl")
            require(isValidRepoSlug(app.owner)) { "Invalid gitReleaseApps owner for ${app.id}: ${app.owner}" }
            require(isValidRepoSlug(app.repo)) { "Invalid gitReleaseApps repo for ${app.id}: ${app.repo}" }
            if (app.provider == GitProviderKind.GITHUB) {
                val host = uri.host?.lowercase()
                require(host == "github.com") { "GitHub repoUrl must use github.com for ${app.id}" }
                val segments = uri.path.orEmpty().trim('/').split('/').filter { it.isNotEmpty() }
                require(
                    segments.size >= 2 &&
                        segments[0].equals(app.owner, ignoreCase = true) &&
                        segments[1].removeSuffix(".git").equals(app.repo, ignoreCase = true),
                ) { "GitHub repoUrl does not match owner/repo for ${app.id}" }
            }
            app.assetFilterRegex?.let { pattern ->
                require(pattern.length <= 256) { "assetFilterRegex exceeds 256 chars for ${app.id}" }
                runCatching { Regex(pattern) }
                    .getOrElse { throw IllegalArgumentException("Invalid assetFilterRegex for ${app.id}: ${it.message}") }
            }
            app.pinnedPackageName?.let { pkg ->
                require(PACKAGE_NAME_REGEX.matches(pkg)) { "Invalid pinnedPackageName for ${app.id}: $pkg" }
            }
            app.pinnedSignerSha256?.let { sha ->
                require(SHA256_HEX_REGEX.matches(sha)) { "Invalid pinnedSignerSha256 for ${app.id}" }
            }
            app.lastInstalledTag?.let { tag ->
                require(tag.length <= 128) { "lastInstalledTag exceeds 128 chars for ${app.id}" }
            }
            app.lastInstalledReleaseId?.let { relId ->
                require(relId.length <= 128) { "lastInstalledReleaseId exceeds 128 chars for ${app.id}" }
            }
            app.lastInstalledVersionCode?.let { code ->
                require(code >= 1L) { "lastInstalledVersionCode must be >= 1 for ${app.id}" }
            }
        }

        val seenIgnored = HashSet<String>(config.ignoredPackages.size)
        for (pkg in config.ignoredPackages) {
            require(PACKAGE_NAME_REGEX.matches(pkg)) { "Invalid ignoredPackages entry: $pkg" }
            require(seenIgnored.add(pkg)) { "Duplicate ignoredPackages entry: $pkg" }
        }

        for ((pkg, sourceId) in config.pinnedPackageSources) {
            require(PACKAGE_NAME_REGEX.matches(pkg)) { "Invalid pinnedPackageSources package key: $pkg" }
            require(sourceId.isNotBlank() && sourceId.length <= 128) {
                "Invalid pinnedPackageSources target for $pkg"
            }
        }
    }

    private fun requireHttpsUrl(raw: String, field: String): URI {
        val uri = runCatching { URI(raw) }.getOrNull()
            ?: throw IllegalArgumentException("Malformed $field: $raw")
        val scheme = uri.scheme?.lowercase()
        val host = uri.host?.lowercase()
        require(scheme == "https" && !host.isNullOrBlank()) {
            "$field must be a valid https:// URL: $raw"
        }
        return uri
    }

    fun encodeInstalledPackages(packages: List<InstalledApp>): String =
        encodeBase64Url(packagesJson.encodeToString(packages.map(InstalledPackageDto::fromDomain)))

    fun decodeInstalledPackages(base64Url: String): List<InstalledApp> =
        packagesJson.decodeFromString<List<InstalledPackageDto>>(decodeBase64Url(base64Url))
            .map(InstalledPackageDto::toDomain)
}
