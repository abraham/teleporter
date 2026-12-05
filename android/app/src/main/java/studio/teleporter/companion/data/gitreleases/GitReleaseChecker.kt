package studio.teleporter.companion.data.gitreleases

import java.net.URI
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import studio.teleporter.companion.BuildConfig
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig

data class GitHttpResponse(
    val statusCode: Int,
    val headers: Map<String, String> = emptyMap(),
    val body: String = "",
) {
    fun header(name: String): String? =
        headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value
}

interface GitHttpClient {
    suspend fun get(url: String, headers: Map<String, String>): GitHttpResponse
}

class OkHttpGitHttpClient(
    private val client: OkHttpClient = OkHttpClient(),
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : GitHttpClient {
    override suspend fun get(url: String, headers: Map<String, String>): GitHttpResponse = withContext(ioDispatcher) {
        val builder = Request.Builder().url(url).get()
        for ((k, v) in headers) {
            builder.header(k, v)
        }
        client.newCall(builder.build()).execute().use { resp ->
            val headerMap = LinkedHashMap<String, String>()
            for (i in 0 until resp.headers.size) {
                headerMap[resp.headers.name(i)] = resp.headers.value(i)
            }
            GitHttpResponse(
                statusCode = resp.code,
                headers = headerMap,
                body = resp.body?.string().orEmpty(),
            )
        }
    }
}

sealed class GitUpdateEvaluation {
    data class UpdateAvailable(
        val release: GitReleaseInfo,
        val matchedAsset: GitReleaseAssetInfo,
    ) : GitUpdateEvaluation()

    data object UpToDate : GitUpdateEvaluation()
    data object SignatureMismatch : GitUpdateEvaluation()
    data object NoCompatibleAsset : GitUpdateEvaluation()
}

/**
 * Lightweight GitHub / GitLab / Gitea release checker for Teleporter Companion.
 * Uses conditional `If-None-Match` ETags and optional Keystore-encrypted PATs; never downloads APKs on Android.
 */
class GitReleaseChecker(
    private val httpClient: GitHttpClient = OkHttpGitHttpClient(),
    private val tokenStore: TokenStore? = null,
    private val githubApiBaseUrl: String = "https://api.github.com",
    private val userAgent: String = "TeleporterCompanion/${BuildConfig.VERSION_NAME}",
) {
    private val json = Json { ignoreUnknownKeys = true }

    suspend fun fetchReleases(
        config: GitReleaseAppConfig,
        etag: String? = null,
    ): GitReleaseCheckResult = when (config.provider) {
        GitProviderKind.GITHUB -> fetchGitHub(config, etag)
        GitProviderKind.GITLAB -> fetchGitLab(config, etag)
        GitProviderKind.GITEA -> fetchGitea(config, etag)
    }

    private suspend fun fetchGitHub(
        config: GitReleaseAppConfig,
        etag: String?,
    ): GitReleaseCheckResult {
        val base = githubApiBaseUrl.trimEnd('/')
        if (config.includePrereleases) {
            return fetchGitHubList(base, config, etag)
        }

        val latestUrl = "$base/repos/${config.owner}/${config.repo}/releases/latest"
        val resp = httpClient.get(latestUrl, buildGitHubHeaders(etag))
        val rateLimit = parseRateLimit(resp)
        val respEtag = resp.header("ETag") ?: etag

        return when (resp.statusCode) {
            304 -> GitReleaseCheckResult.NotModified(respEtag, rateLimit)
            200 -> {
                val release = parseGitHubRelease(json.parseToJsonElement(resp.body).jsonObject)
                if (release.apkAssets.isNotEmpty()) {
                    GitReleaseCheckResult.Releases(listOf(release), respEtag, rateLimit)
                } else {
                    fetchGitHubList(base, config, etag = null)
                }
            }
            404 -> fetchGitHubList(base, config, etag = null)
            else -> throw mapHttpError(resp, latestUrl, config.owner, config.repo, rateLimit)
        }
    }

    private suspend fun fetchGitHubList(
        base: String,
        config: GitReleaseAppConfig,
        etag: String?,
    ): GitReleaseCheckResult {
        val listUrl = "$base/repos/${config.owner}/${config.repo}/releases?per_page=10"
        val resp = httpClient.get(listUrl, buildGitHubHeaders(etag))
        val rateLimit = parseRateLimit(resp)
        val respEtag = resp.header("ETag") ?: etag

        return when (resp.statusCode) {
            304 -> GitReleaseCheckResult.NotModified(respEtag, rateLimit)
            200 -> {
                val arr = json.parseToJsonElement(resp.body).jsonArray
                val releases = arr
                    .map { parseGitHubRelease(it.jsonObject) }
                    .filter { !it.isDraft && (config.includePrereleases || !it.isPrerelease) }
                GitReleaseCheckResult.Releases(releases, respEtag, rateLimit)
            }
            else -> throw mapHttpError(resp, listUrl, config.owner, config.repo, rateLimit)
        }
    }

    private suspend fun fetchGitLab(
        config: GitReleaseAppConfig,
        etag: String?,
    ): GitReleaseCheckResult {
        val host = extractHost(config.repoUrl, defaultHost = "gitlab.com")
        val encodedPath = URLEncoder.encode("${config.owner}/${config.repo}", StandardCharsets.UTF_8.name())
        val url = "https://$host/api/v4/projects/$encodedPath/releases?per_page=10"

        val headers = LinkedHashMap<String, String>()
        headers["User-Agent"] = userAgent
        if (!etag.isNullOrBlank()) headers["If-None-Match"] = etag
        tokenStore?.readToken(KeystoreTokenStore.ACCOUNT_GITLAB)?.takeIf { it.isNotBlank() }?.let {
            headers["PRIVATE-TOKEN"] = it
        }

        val resp = httpClient.get(url, headers)
        val rateLimit = parseRateLimit(resp)
        val respEtag = resp.header("ETag") ?: etag

        return when (resp.statusCode) {
            304 -> GitReleaseCheckResult.NotModified(respEtag, rateLimit)
            200 -> {
                val arr = json.parseToJsonElement(resp.body).jsonArray
                val releases = arr.map { parseGitLabRelease(it.jsonObject) }
                    .filter { config.includePrereleases || !it.isPrerelease }
                GitReleaseCheckResult.Releases(releases, respEtag, rateLimit)
            }
            else -> throw mapHttpError(resp, url, config.owner, config.repo, rateLimit)
        }
    }

    private suspend fun fetchGitea(
        config: GitReleaseAppConfig,
        etag: String?,
    ): GitReleaseCheckResult {
        val host = extractHost(config.repoUrl, defaultHost = "codeberg.org")
        val url = "https://$host/api/v1/repos/${config.owner}/${config.repo}/releases?limit=10"

        val headers = LinkedHashMap<String, String>()
        headers["User-Agent"] = userAgent
        if (!etag.isNullOrBlank()) headers["If-None-Match"] = etag
        tokenStore?.readToken(KeystoreTokenStore.ACCOUNT_GITEA)?.takeIf { it.isNotBlank() }?.let {
            headers["Authorization"] = "token $it"
        }

        val resp = httpClient.get(url, headers)
        val rateLimit = parseRateLimit(resp)
        val respEtag = resp.header("ETag") ?: etag

        return when (resp.statusCode) {
            304 -> GitReleaseCheckResult.NotModified(respEtag, rateLimit)
            200 -> {
                val arr = json.parseToJsonElement(resp.body).jsonArray
                val releases = arr
                    .map { parseGitHubRelease(it.jsonObject) } // Gitea release JSON uses the same schema as GitHub
                    .filter { !it.isDraft && (config.includePrereleases || !it.isPrerelease) }
                GitReleaseCheckResult.Releases(releases, respEtag, rateLimit)
            }
            else -> throw mapHttpError(resp, url, config.owner, config.repo, rateLimit)
        }
    }

    private fun buildGitHubHeaders(etag: String?): Map<String, String> {
        val headers = LinkedHashMap<String, String>()
        headers["Accept"] = "application/vnd.github+json"
        headers["X-GitHub-Api-Version"] = "2022-11-28"
        headers["User-Agent"] = userAgent
        if (!etag.isNullOrBlank()) {
            headers["If-None-Match"] = etag
        }
        tokenStore?.readToken(KeystoreTokenStore.ACCOUNT_GITHUB)?.takeIf { it.isNotBlank() }?.let {
            headers["Authorization"] = "Bearer $it"
        }
        return headers
    }

    private fun parseGitHubRelease(obj: JsonObject): GitReleaseInfo {
        val id = obj["id"]?.jsonPrimitive?.contentOrNull
            ?: throw GitReleaseException.ParseError("Missing release id")
        val tagName = obj["tag_name"]?.jsonPrimitive?.contentOrNull
            ?: throw GitReleaseException.ParseError("Missing tag_name")
        val name = obj["name"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() } ?: tagName
        val body = obj["body"]?.jsonPrimitive?.contentOrNull.orEmpty()
        val isDraft = obj["draft"]?.jsonPrimitive?.booleanOrNull ?: false
        val isPrerelease = obj["prerelease"]?.jsonPrimitive?.booleanOrNull ?: false
        val publishedAt = obj["published_at"]?.jsonPrimitive?.contentOrNull
        val assets = (obj["assets"] as? JsonArray)?.mapNotNull { el ->
            val a = el as? JsonObject ?: return@mapNotNull null
            val aName = a["name"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val dlUrl = a["browser_download_url"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val size = a["size"]?.jsonPrimitive?.longOrNull ?: 0L
            GitReleaseAssetInfo(name = aName, size = size, downloadUrl = dlUrl)
        }.orEmpty()

        return GitReleaseInfo(
            id = id,
            tagName = tagName,
            name = name,
            body = body,
            isDraft = isDraft,
            isPrerelease = isPrerelease,
            publishedAt = publishedAt,
            assets = assets,
        )
    }

    private fun parseGitLabRelease(obj: JsonObject): GitReleaseInfo {
        val tagName = obj["tag_name"]?.jsonPrimitive?.contentOrNull
            ?: throw GitReleaseException.ParseError("Missing GitLab tag_name")
        val name = obj["name"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() } ?: tagName
        val body = obj["description"]?.jsonPrimitive?.contentOrNull.orEmpty()
        val releasedAt = obj["released_at"]?.jsonPrimitive?.contentOrNull
        val upcoming = obj["upcoming_release"]?.jsonPrimitive?.booleanOrNull ?: false
        val links = (obj["assets"] as? JsonObject)?.get("links") as? JsonArray
        val assets = links?.mapNotNull { el ->
            val link = el as? JsonObject ?: return@mapNotNull null
            val aName = link["name"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val dlUrl = link["direct_asset_url"]?.jsonPrimitive?.contentOrNull
                ?: link["url"]?.jsonPrimitive?.contentOrNull
                ?: return@mapNotNull null
            GitReleaseAssetInfo(name = aName, size = 0L, downloadUrl = dlUrl)
        }.orEmpty()

        return GitReleaseInfo(
            id = tagName,
            tagName = tagName,
            name = name,
            body = body,
            isDraft = false,
            isPrerelease = upcoming || tagName.contains("-"),
            publishedAt = releasedAt,
            assets = assets,
        )
    }

    private fun parseRateLimit(resp: GitHttpResponse): GitRateLimitInfo? {
        val limit = resp.header("X-RateLimit-Limit")?.toIntOrNull()
        val remaining = resp.header("X-RateLimit-Remaining")?.toIntOrNull()
        val reset = resp.header("X-RateLimit-Reset")?.toLongOrNull()
            ?: resp.header("Retry-After")?.toLongOrNull()?.let { (System.currentTimeMillis() / 1000L) + it }
        if (limit == null && remaining == null && reset == null) return null
        return GitRateLimitInfo(limit = limit, remaining = remaining, resetEpochSeconds = reset)
    }

    private fun mapHttpError(
        resp: GitHttpResponse,
        url: String,
        owner: String,
        repo: String,
        rateLimit: GitRateLimitInfo?,
    ): GitReleaseException = when (resp.statusCode) {
        401 -> GitReleaseException.Unauthorized()
        404 -> GitReleaseException.RepositoryNotFound(owner, repo)
        429 -> GitReleaseException.RateLimited(rateLimit?.resetEpochSeconds, extractMessage(resp.body))
        403 -> {
            val msg = extractMessage(resp.body)
            if (rateLimit?.remaining == 0 || resp.header("Retry-After") != null || msg?.contains("rate limit", ignoreCase = true) == true) {
                GitReleaseException.RateLimited(rateLimit?.resetEpochSeconds, msg)
            } else {
                GitReleaseException.HttpError(url, 403)
            }
        }
        else -> GitReleaseException.HttpError(url, resp.statusCode)
    }

    private fun extractMessage(body: String): String? = runCatching {
        json.parseToJsonElement(body).jsonObject["message"]?.jsonPrimitive?.contentOrNull
    }.getOrNull()

    private fun extractHost(repoUrl: String, defaultHost: String): String =
        runCatching { URI(repoUrl).host?.lowercase() }.getOrNull()?.takeIf { it.isNotBlank() } ?: defaultHost

    companion object {
        /**
         * Evaluates whether [releases] contain an eligible update for [installed] without downloading any APK.
         */
        fun evaluateUpdate(
            config: GitReleaseAppConfig,
            installed: InstalledAppInfo,
            releases: List<GitReleaseInfo>,
            supportedAbis: List<String>,
        ): GitUpdateEvaluation {
            val chosen = releases.firstNotNullOfOrNull { rel ->
                if (rel.isDraft || (!config.includePrereleases && rel.isPrerelease)) return@firstNotNullOfOrNull null
                val asset = ApkAssetMatcher.selectBest(rel.assets, supportedAbis, config.assetFilterRegex)
                    ?: return@firstNotNullOfOrNull null
                rel to asset
            } ?: return GitUpdateEvaluation.NoCompatibleAsset

            val (release, asset) = chosen

            val pinnedSigner = config.pinnedSignerSha256
            if (pinnedSigner != null && installed.signerSha256s.isNotEmpty() && !installed.matchesSigner(pinnedSigner)) {
                return GitUpdateEvaluation.SignatureMismatch
            }

            if (config.lastInstalledReleaseId != null && config.lastInstalledReleaseId == release.id) {
                return GitUpdateEvaluation.UpToDate
            }
            if (config.lastInstalledTag != null &&
                VersionComparator.normalizeTag(config.lastInstalledTag) == VersionComparator.normalizeTag(release.tagName)
            ) {
                return GitUpdateEvaluation.UpToDate
            }

            val candidateSemVer = VersionComparator.parse(release.tagName)
            if (candidateSemVer != null) {
                val installedSemVer = VersionComparator.parse(installed.versionName)
                if (installedSemVer != null && candidateSemVer <= installedSemVer) {
                    return GitUpdateEvaluation.UpToDate
                }
                val lastTagSemVer = config.lastInstalledTag?.let { VersionComparator.parse(it) }
                if (lastTagSemVer != null && candidateSemVer <= lastTagSemVer) {
                    return GitUpdateEvaluation.UpToDate
                }
            }

            return GitUpdateEvaluation.UpdateAvailable(release = release, matchedAsset = asset)
        }
    }
}
