package studio.teleporter.companion

import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import studio.teleporter.companion.data.gitreleases.ApkAssetMatcher
import studio.teleporter.companion.data.gitreleases.GitHttpClient
import studio.teleporter.companion.data.gitreleases.GitHttpResponse
import studio.teleporter.companion.data.gitreleases.GitReleaseAssetInfo
import studio.teleporter.companion.data.gitreleases.GitReleaseCheckResult
import studio.teleporter.companion.data.gitreleases.GitReleaseChecker
import studio.teleporter.companion.data.gitreleases.GitReleaseException
import studio.teleporter.companion.data.gitreleases.GitUpdateEvaluation
import studio.teleporter.companion.data.gitreleases.KeystoreTokenStore
import studio.teleporter.companion.data.gitreleases.TokenStore
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig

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
        val tokens = InMemoryTokenStore(mutableMapOf(KeystoreTokenStore.ACCOUNT_GITHUB to "ghp_secret"))
        val checker = GitReleaseChecker(httpClient = http, tokenStore = tokens)

        val cfg = GitReleaseAppConfig(
            id = "gh-fixture",
            provider = GitProviderKind.GITHUB,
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

        // 1. Initial stable fetch with PAT header
        val first = checker.fetchReleases(cfg) as GitReleaseCheckResult.Releases
        assertEquals(etag, first.etag)
        assertEquals("v1.1.0", first.releases.first().tagName)
        assertEquals("Bearer ghp_secret", http.requests[0].second["Authorization"])

        // 2. Subsequent conditional request returns 304 NotModified
        val second = checker.fetchReleases(cfg, etag = etag)
        assertTrue(second is GitReleaseCheckResult.NotModified)
        assertEquals(etag, http.requests[1].second["If-None-Match"])

        // 3. Pre-release toggle returns v1.2.0-beta.1
        val pre = checker.fetchReleases(cfg.copy(includePrereleases = true)) as GitReleaseCheckResult.Releases
        assertEquals("v1.2.0-beta.1", pre.releases.first().tagName)

        // 4. Rate limit 403 maps cleanly
        val limitedChecker = GitReleaseChecker(
            httpClient = RecordingGitHttpClient { _, _ ->
                GitHttpResponse(403, mapOf("X-RateLimit-Remaining" to "0", "X-RateLimit-Reset" to "1800001234"), """{"message":"API rate limit exceeded"}""")
            },
        )
        try {
            limitedChecker.fetchReleases(cfg)
            fail("Expected RateLimited")
        } catch (e: GitReleaseException.RateLimited) {
            assertEquals(1800001234L, e.resetEpochSeconds)
        }

        // 5. 404 on /releases/latest falls back to /releases?per_page=10
        val fallbackHttp = RecordingGitHttpClient { url, _ ->
            if (url.endsWith("/releases/latest")) GitHttpResponse(404)
            else GitHttpResponse(200, mapOf("ETag" to "\"fb\""), listJson)
        }
        val fb = GitReleaseChecker(httpClient = fallbackHttp).fetchReleases(cfg) as GitReleaseCheckResult.Releases
        assertEquals("v1.1.0", fb.releases.first().tagName)

        // 6. 401 Unauthorized and 429 Retry-After
        try {
            GitReleaseChecker(RecordingGitHttpClient { _, _ -> GitHttpResponse(401) }).fetchReleases(cfg)
            fail("Expected Unauthorized")
        } catch (_: GitReleaseException.Unauthorized) {
            // expected
        }
        try {
            GitReleaseChecker(RecordingGitHttpClient { _, _ -> GitHttpResponse(429, mapOf("Retry-After" to "90")) }).fetchReleases(cfg)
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
                KeystoreTokenStore.ACCOUNT_GITLAB to "glpat_123",
                KeystoreTokenStore.ACCOUNT_GITEA to "gitea_456",
            )
        )
        val checker = GitReleaseChecker(httpClient = http, tokenStore = tokens)

        val glCfg = GitReleaseAppConfig(
            id = "gl", provider = GitProviderKind.GITLAB, displayName = "GL",
            repoUrl = "https://gitlab.com/o/r", owner = "o", repo = "r",
        )
        val glRes = checker.fetchReleases(glCfg) as GitReleaseCheckResult.Releases
        assertEquals("v2.0.0", glRes.releases.first().tagName)
        assertEquals("app-v2.0.0-arm64-v8a.apk", glRes.releases.first().apkAssets.first().name)
        assertEquals("glpat_123", http.requests[0].second["PRIVATE-TOKEN"])

        val gtCfg = GitReleaseAppConfig(
            id = "gt", provider = GitProviderKind.GITEA, displayName = "GT",
            repoUrl = "https://codeberg.org/a/b", owner = "a", repo = "b",
        )
        val gtRes = checker.fetchReleases(gtCfg) as GitReleaseCheckResult.Releases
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
        assertNull(ApkAssetMatcher.selectBest(listOf(assets[0]), listOf("arm64-v8a"))) // 32-bit excluded on 64-bit-only

        val release = studio.teleporter.companion.data.gitreleases.GitReleaseInfo(
            id = "2", tagName = "v1.1.0", name = "v1.1.0", body = "Fixes",
            isDraft = false, isPrerelease = false, assets = assets,
        )
        val cfg = GitReleaseAppConfig(
            id = "gh", provider = GitProviderKind.GITHUB, displayName = "App",
            repoUrl = "https://github.com/o/r", owner = "o", repo = "r",
            pinnedPackageName = "org.example.app", pinnedSignerSha256 = signerA,
            lastInstalledTag = "v1.0.0", lastInstalledReleaseId = "1",
        )

        // Newer version + matching signer -> UpdateAvailable
        val installedOld = InstalledAppInfo(
            packageName = "org.example.app", appName = "App", versionCode = 1, versionName = "1.0.0",
            signerSha256s = listOf(signerA),
        )
        val avail = GitReleaseChecker.evaluateUpdate(cfg, installedOld, listOf(release), listOf("arm64-v8a"))
        assertTrue(avail is GitUpdateEvaluation.UpdateAvailable)

        // Already at 1.1.0 -> UpToDate (SemVer guard)
        val installedSame = installedOld.copy(versionCode = 2, versionName = "1.1.0")
        assertEquals(
            GitUpdateEvaluation.UpToDate,
            GitReleaseChecker.evaluateUpdate(cfg, installedSame, listOf(release), listOf("arm64-v8a")),
        )

        // Installed app signed by Play Store key -> SignatureMismatch
        val installedPlay = installedOld.copy(signerSha256s = listOf(signerPlay))
        assertEquals(
            GitUpdateEvaluation.SignatureMismatch,
            GitReleaseChecker.evaluateUpdate(cfg, installedPlay, listOf(release), listOf("arm64-v8a")),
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
