package studio.teleporter.companion

import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import studio.teleporter.companion.domain.engine.GitCachedUpdateEvaluation
import studio.teleporter.companion.domain.engine.GitUpdateEvaluator
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.domain.model.TokenStore
import studio.teleporter.companion.gitreleases.ApkAssetMatcher
import studio.teleporter.companion.gitreleases.GitHttpClient
import studio.teleporter.companion.gitreleases.GitHttpResponse
import studio.teleporter.companion.gitreleases.GitReleaseAssetInfo
import studio.teleporter.companion.gitreleases.GitReleaseCheckResult
import studio.teleporter.companion.gitreleases.GitReleaseChecker
import studio.teleporter.companion.gitreleases.GitReleaseException
import studio.teleporter.companion.gitreleases.GitReleaseInfo
import studio.teleporter.companion.gitreleases.GitUpdateEvaluation

private class RecordingGitHttpClient(
    private val handler: (String, Map<String, String>) -> GitHttpResponse,
) : GitHttpClient {
    val requests = mutableListOf<Pair<String, Map<String, String>>>()

    override suspend fun get(url: String, headers: Map<String, String>): GitHttpResponse {
        requests.add(url to headers)
        return handler(url, headers)
    }
}

private class InMemoryTokenStore(
    private val map: MutableMap<String, String> = mutableMapOf(),
) : TokenStore {
    override fun readToken(account: String): String? = map[account]
    override fun saveToken(account: String, token: String) { map[account] = token }
    override fun deleteToken(account: String) { map.remove(account) }
}

class GitReleaseCheckerTest {
    private val fixturesDir = File("../../shared/fixtures/github")

    @Test
    fun githubCheckerSupportsETag304PatAuthPrereleasesAndRateLimits() = runBlocking {
        val latestJson = File(fixturesDir, "latest-release.json").readText()
        val listJson = File(fixturesDir, "releases-list.json").readText()
        val etag = "W/\"gh-123\""

        val http = RecordingGitHttpClient { url, headers ->
            if (headers["If-None-Match"] == etag) {
                GitHttpResponse(304, mapOf("ETag" to etag, "X-RateLimit-Remaining" to "59"))
            } else if (url.endsWith("/releases/latest")) {
                GitHttpResponse(200, mapOf("ETag" to etag, "X-RateLimit-Limit" to "60", "X-RateLimit-Remaining" to "59"), latestJson)
            } else if (url.contains("/releases?per_page=")) {
                GitHttpResponse(200, mapOf("ETag" to "\"list\""), listJson)
            } else {
                GitHttpResponse(404)
            }
        }
        val tokens = InMemoryTokenStore(mutableMapOf(TokenStore.ACCOUNT_GITHUB to "ghp_secret"))
        val checker = GitReleaseChecker(httpClient = http, tokenStore = tokens)

        val app = GitReleaseApp(
            id = "gh-fixture",
            provider = GitProvider.GITHUB,
            displayName = "Fixture App",
            repoUrl = "https://github.com/teleporter-studio/fixture-app",
            owner = "teleporter-studio",
            repo = "fixture-app",
            includePrereleases = false,
            pinnedPackageName = "studio.teleporter.fixtureapp",
            pinnedSignerSha256 = "A".repeat(64),
            lastInstalledTag = "v1.0.0",
            lastInstalledReleaseId = "9001001",
        )

        val first = checker.fetchReleases(app) as GitReleaseCheckResult.Releases
        assertEquals(etag, first.etag)
        assertEquals("v1.1.0", first.releases.first().tagName)
        assertEquals("Bearer ghp_secret", http.requests[0].second["Authorization"])

        val second = checker.fetchReleases(app, etag = etag)
        assertTrue(second is GitReleaseCheckResult.NotModified)
        assertEquals(etag, http.requests[1].second["If-None-Match"])

        val pre = checker.fetchReleases(app.copy(includePrereleases = true)) as GitReleaseCheckResult.Releases
        assertEquals("v1.2.0-beta.1", pre.releases.first().tagName)

        val limitedChecker = GitReleaseChecker(
            httpClient = RecordingGitHttpClient { _, _ ->
                GitHttpResponse(403, mapOf("X-RateLimit-Remaining" to "0", "X-RateLimit-Reset" to "1800001234"), """{"message":"API rate limit exceeded"}""")
            },
        )
        try {
            limitedChecker.fetchReleases(app)
            fail("Expected RateLimited")
        } catch (e: GitReleaseException.RateLimited) {
            assertEquals(1800001234L, e.resetEpochSeconds)
        }

        val fallbackHttp = RecordingGitHttpClient { url, _ ->
            if (url.endsWith("/releases/latest")) GitHttpResponse(404)
            else GitHttpResponse(200, mapOf("ETag" to "\"fb\""), listJson)
        }
        val fb = GitReleaseChecker(httpClient = fallbackHttp).fetchReleases(app) as GitReleaseCheckResult.Releases
        assertEquals("v1.1.0", fb.releases.first().tagName)

        try {
            GitReleaseChecker(RecordingGitHttpClient { _, _ -> GitHttpResponse(401) }).fetchReleases(app)
            fail("Expected Unauthorized")
        } catch (_: GitReleaseException.Unauthorized) {
            // expected
        }
        try {
            GitReleaseChecker(RecordingGitHttpClient { _, _ -> GitHttpResponse(429, mapOf("Retry-After" to "90")) }).fetchReleases(app)
            fail("Expected RateLimited on 429")
        } catch (e: GitReleaseException.RateLimited) {
            assertTrue((e.resetEpochSeconds ?: 0L) > 0L)
        }
    }

    @Test
    fun gitlabAndGiteaAdaptersParseReleasesAndSendProviderAuthHeaders() = runBlocking {
        val gitlabJson = """
            [
              {
                "tag_name": "v2.0.0",
                "name": "v2.0.0",
                "description": "GitLab release notes",
                "upcoming_release": false,
                "assets": {
                  "links": [
                    { "name": "app-v2.0.0-arm64-v8a.apk", "direct_asset_url": "https://gitlab.com/o/r/-/releases/v2.0.0/downloads/app.apk" }
                  ]
                }
              }
            ]
        """.trimIndent()
        val giteaJson = """
            [
              {
                "id": 77,
                "tag_name": "v3.1.0",
                "name": "Codeberg 3.1",
                "body": "Notes",
                "draft": false,
                "prerelease": false,
                "assets": [
                  { "name": "cool-universal.apk", "size": 1234, "browser_download_url": "https://codeberg.org/a/b/releases/download/v3.1.0/cool-universal.apk" }
                ]
              }
            ]
        """.trimIndent()

        val http = RecordingGitHttpClient { url, _ ->
            when {
                url.contains("gitlab.com/api/v4") -> GitHttpResponse(200, mapOf("ETag" to "\"gl\""), gitlabJson)
                url.contains("codeberg.org/api/v1") -> GitHttpResponse(200, mapOf("ETag" to "\"gt\""), giteaJson)
                else -> GitHttpResponse(404)
            }
        }
        val tokens = InMemoryTokenStore(
            mutableMapOf(
                TokenStore.ACCOUNT_GITLAB to "glpat_123",
                TokenStore.ACCOUNT_GITEA to "gitea_456",
            )
        )
        val checker = GitReleaseChecker(httpClient = http, tokenStore = tokens)

        val glApp = GitReleaseApp(
            id = "gl", provider = GitProvider.GITLAB, displayName = "GL",
            repoUrl = "https://gitlab.com/o/r", owner = "o", repo = "r",
        )
        val glRes = checker.fetchReleases(glApp) as GitReleaseCheckResult.Releases
        assertEquals("v2.0.0", glRes.releases.first().tagName)
        assertEquals("app-v2.0.0-arm64-v8a.apk", glRes.releases.first().apkAssets.first().name)
        assertEquals("glpat_123", http.requests[0].second["PRIVATE-TOKEN"])

        val gtApp = GitReleaseApp(
            id = "gt", provider = GitProvider.GITEA, displayName = "GT",
            repoUrl = "https://codeberg.org/a/b", owner = "a", repo = "b",
        )
        val gtRes = checker.fetchReleases(gtApp) as GitReleaseCheckResult.Releases
        assertEquals("v3.1.0", gtRes.releases.first().tagName)
        assertEquals("token gitea_456", http.requests[1].second["Authorization"])
    }

    @Test
    fun assetMatcherAndUpdateEvaluatorRespect64BitOnlyAbisSignersAndSemVer() {
        val signerA = "A".repeat(64)
        val signerPlay = "B".repeat(64)

        val assets = listOf(
            GitReleaseAssetInfo("app-v1.1.0-armeabi-v7a.apk", 100, "https://example.com/32.apk"),
            GitReleaseAssetInfo("app-v1.1.0-arm64-v8a.apk", 100, "https://example.com/64.apk"),
            GitReleaseAssetInfo("app-v1.1.0-universal.apk", 100, "https://example.com/uni.apk"),
            GitReleaseAssetInfo("app-v1.1.0-arm64-v8a.apk.sha256", 64, "https://example.com/sha"),
        )

        assertEquals("app-v1.1.0-arm64-v8a.apk", ApkAssetMatcher.selectBest(assets, listOf("arm64-v8a"))?.name)
        assertNull(ApkAssetMatcher.selectBest(listOf(assets[0]), listOf("arm64-v8a")))

        val release = GitReleaseInfo(
            id = "2", tagName = "v1.1.0", name = "v1.1.0", body = "Fixes",
            isDraft = false, isPrerelease = false, assets = assets,
        )
        val app = GitReleaseApp(
            id = "gh", provider = GitProvider.GITHUB, displayName = "App",
            repoUrl = "https://github.com/o/r", owner = "o", repo = "r",
            pinnedPackageName = "org.example.app", pinnedSignerSha256 = signerA,
            lastInstalledTag = "v1.0.0", lastInstalledReleaseId = "1",
        )

        val installedOld = InstalledApp(
            packageName = "org.example.app", appName = "App", versionCode = 1, versionName = "1.0.0",
            signerSha256s = listOf(signerA),
        )
        val avail = GitUpdateEvaluator.evaluateReleases(app, installedOld, listOf(release), listOf("arm64-v8a"))
        assertTrue(avail is GitUpdateEvaluation.UpdateAvailable)

        val installedSame = installedOld.copy(versionCode = 2, versionName = "1.1.0")
        assertEquals(
            GitUpdateEvaluation.UpToDate,
            GitUpdateEvaluator.evaluateReleases(app, installedSame, listOf(release), listOf("arm64-v8a")),
        )

        val installedPlay = installedOld.copy(signerSha256s = listOf(signerPlay))
        assertEquals(
            GitUpdateEvaluation.SignatureMismatch,
            GitUpdateEvaluator.evaluateReleases(app, installedPlay, listOf(release), listOf("arm64-v8a")),
        )

        // Direct cached release evaluation (used on HTTP 304 NotModified without synthetic assets).
        assertEquals(
            GitCachedUpdateEvaluation.UpdateAvailable,
            GitUpdateEvaluator.evaluateVersionAndSigner(app, installedOld, "2", "v1.1.0"),
        )
        assertEquals(
            GitCachedUpdateEvaluation.UpToDate,
            GitUpdateEvaluator.evaluateVersionAndSigner(app, installedOld, "1", "v1.0.0"),
        )
        assertEquals(
            GitCachedUpdateEvaluation.SignatureMismatch,
            GitUpdateEvaluator.evaluateVersionAndSigner(app, installedPlay, "2", "v1.1.0"),
        )

        // The last install may have been made on another phone, which says nothing about an older copy on this one.
        val installedElsewhere = app.copy(
            lastInstalledTag = "nightly-2", lastInstalledReleaseId = "2", lastInstalledVersionCode = 2,
        )
        assertEquals(
            GitCachedUpdateEvaluation.UpdateAvailable,
            GitUpdateEvaluator.evaluateVersionAndSigner(installedElsewhere, installedOld, "2", "nightly-2"),
        )
        assertEquals(
            GitCachedUpdateEvaluation.UpToDate,
            GitUpdateEvaluator.evaluateVersionAndSigner(installedElsewhere, installedSame, "2", "nightly-2"),
        )
    }

    @Test
    fun assetFilterRegexValidationAcceptsBlankOrValidAndRejectsInvalidSyntax() {
        assertNull(ApkAssetMatcher.validateFilterRegex(null))
        assertNull(ApkAssetMatcher.validateFilterRegex("   "))
        assertNull(ApkAssetMatcher.validateFilterRegex(".*arm64.*\\.apk$"))

        val error = ApkAssetMatcher.validateFilterRegex("[unclosed")
        assertTrue(error != null && error.contains("Invalid asset filter regex"))
    }
}
