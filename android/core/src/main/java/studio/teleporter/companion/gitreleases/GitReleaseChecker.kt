package studio.teleporter.companion.gitreleases

import java.net.URI
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.TokenStore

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
 * Uses conditional `If-None-Match` ETags and optional PATs via [TokenStore]; never downloads APKs.
 */
class GitReleaseChecker(
    private val httpClient: GitHttpClient,
    private val tokenStore: TokenStore? = null,
    private val githubApiBaseUrl: String = "https://api.github.com",
    private val userAgent: String = "TeleporterCompanion",
) {
    private val json = Json { ignoreUnknownKeys = true }

    suspend fun fetchReleases(
        app: GitReleaseApp,
        etag: String? = null,
    ): GitReleaseCheckResult {
        validateOwnerAndRepo(app.owner, app.repo)
        return when (app.provider) {
            GitProvider.GITHUB -> fetchGitHub(app, etag)
            GitProvider.GITLAB -> fetchGitLab(app, etag)
            GitProvider.GITEA -> fetchGitea(app, etag)
        }
    }

    private fun validateOwnerAndRepo(owner: String, repo: String) {
        if (!studio.teleporter.companion.sync.SyncProtocolCodec.isValidRepoSlug(owner) ||
            !studio.teleporter.companion.sync.SyncProtocolCodec.isValidRepoSlug(repo)
        ) {
            throw GitReleaseException.ParseError("Invalid repository owner/repo slug: $owner/$repo")
        }
    }

    private suspend fun fetchGitHub(
        app: GitReleaseApp,
        etag: String?,
    ): GitReleaseCheckResult {
        val base = githubApiBaseUrl.trimEnd('/')
        if (app.includePrereleases) {
            return fetchGitHubList(base, app, etag)
        }

        val latestUrl = "$base/repos/${app.owner}/${app.repo}/releases/latest"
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
                    fetchGitHubList(base, app, etag = null)
                }
            }
            404 -> fetchGitHubList(base, app, etag = null)
            else -> throw mapHttpError(resp, latestUrl, app.owner, app.repo, rateLimit)
        }
    }

    private suspend fun fetchGitHubList(
        base: String,
        app: GitReleaseApp,
        etag: String?,
    ): GitReleaseCheckResult {
        val listUrl = "$base/repos/${app.owner}/${app.repo}/releases?per_page=10"
        val resp = httpClient.get(listUrl, buildGitHubHeaders(etag))
        val rateLimit = parseRateLimit(resp)
        val respEtag = resp.header("ETag") ?: etag

        return when (resp.statusCode) {
            304 -> GitReleaseCheckResult.NotModified(respEtag, rateLimit)
            200 -> {
                val arr = json.parseToJsonElement(resp.body).jsonArray
                val releases = arr
                    .map { parseGitHubRelease(it.jsonObject) }
                    .filter { !it.isDraft && (app.includePrereleases || !it.isPrerelease) }
                GitReleaseCheckResult.Releases(releases, respEtag, rateLimit)
            }
            else -> throw mapHttpError(resp, listUrl, app.owner, app.repo, rateLimit)
        }
    }

    private suspend fun fetchGitLab(
        app: GitReleaseApp,
        etag: String?,
    ): GitReleaseCheckResult {
        val host = extractHost(app.repoUrl, defaultHost = "gitlab.com")
        val encodedPath = URLEncoder.encode("${app.owner}/${app.repo}", StandardCharsets.UTF_8.name())
        val url = "https://$host/api/v4/projects/$encodedPath/releases?per_page=10"

        val headers = LinkedHashMap<String, String>()
        headers["User-Agent"] = userAgent
        if (!etag.isNullOrBlank()) headers["If-None-Match"] = etag
        // Scope stored GitLab PAT strictly to gitlab.com so synced custom hosts cannot exfiltrate it.
        if (host.equals("gitlab.com", ignoreCase = true)) {
            tokenStore?.readToken(TokenStore.ACCOUNT_GITLAB)?.takeIf { it.isNotBlank() }?.let {
                headers["PRIVATE-TOKEN"] = it
            }
        }

        val resp = httpClient.get(url, headers)
        val rateLimit = parseRateLimit(resp)
        val respEtag = resp.header("ETag") ?: etag

        return when (resp.statusCode) {
            304 -> GitReleaseCheckResult.NotModified(respEtag, rateLimit)
            200 -> {
                val arr = json.parseToJsonElement(resp.body).jsonArray
                val releases = arr.map { parseGitLabRelease(it.jsonObject) }
                    .filter { app.includePrereleases || !it.isPrerelease }
                GitReleaseCheckResult.Releases(releases, respEtag, rateLimit)
            }
            else -> throw mapHttpError(resp, url, app.owner, app.repo, rateLimit)
        }
    }

    private suspend fun fetchGitea(
        app: GitReleaseApp,
        etag: String?,
    ): GitReleaseCheckResult {
        val host = extractHost(app.repoUrl, defaultHost = "codeberg.org")
        val url = "https://$host/api/v1/repos/${app.owner}/${app.repo}/releases?limit=10"

        val headers = LinkedHashMap<String, String>()
        headers["User-Agent"] = userAgent
        if (!etag.isNullOrBlank()) headers["If-None-Match"] = etag
        // Scope stored Gitea/Codeberg PAT strictly to codeberg.org so synced custom hosts cannot exfiltrate it.
        if (host.equals("codeberg.org", ignoreCase = true)) {
            tokenStore?.readToken(TokenStore.ACCOUNT_GITEA)?.takeIf { it.isNotBlank() }?.let {
                headers["Authorization"] = "token $it"
            }
        }

        val resp = httpClient.get(url, headers)
        val rateLimit = parseRateLimit(resp)
        val respEtag = resp.header("ETag") ?: etag

        return when (resp.statusCode) {
            304 -> GitReleaseCheckResult.NotModified(respEtag, rateLimit)
            200 -> {
                val arr = json.parseToJsonElement(resp.body).jsonArray
                val releases = arr
                    .map { parseGitHubRelease(it.jsonObject) }
                    .filter { !it.isDraft && (app.includePrereleases || !it.isPrerelease) }
                GitReleaseCheckResult.Releases(releases, respEtag, rateLimit)
            }
            else -> throw mapHttpError(resp, url, app.owner, app.repo, rateLimit)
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
        tokenStore?.readToken(TokenStore.ACCOUNT_GITHUB)?.takeIf { it.isNotBlank() }?.let {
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

    private fun extractHost(repoUrl: String, defaultHost: String): String {
        val uri = runCatching { URI(repoUrl.trim()) }.getOrNull()
            ?: throw GitReleaseException.ParseError("Invalid repository URL: $repoUrl")
        if (uri.scheme?.lowercase() != "https") {
            throw GitReleaseException.ParseError("Repository URL must use https://: $repoUrl")
        }
        val host = uri.host?.lowercase()?.takeIf { it.isNotBlank() } ?: defaultHost
        if (host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]") {
            throw GitReleaseException.ParseError("Loopback host not permitted: $host")
        }
        return host
    }
}
